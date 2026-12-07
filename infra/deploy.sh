#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# EFT CCY0010 - Arquitectura de 3 capas en AWS
# Despliegue reproducible: VPC 2 AZ, ALB + ASG, RDS Multi-AZ y sitio S3.
#
# Uso:   bash infra/deploy.sh
# Requisitos: AWS CLI v2 con credenciales del Learner Lab, bash, openssl.
# Region por defecto: us-east-1 (override con AWS_REGION=...)
# ---------------------------------------------------------------------------
set -euo pipefail

REGION="${AWS_REGION:-us-east-1}"
PROYECTO="EFT-CCY0010"
INICIALES="MH"
SUF="mh"
KEY_NAME="${KEY_NAME:-vockey}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
HTML="$ROOT/web/index.html"
UD="$ROOT/infra/user-data.sh"
ESTADO="$ROOT/.estado-despliegue.txt"

log() { echo ""; echo "== $* =="; }

log "0. Verificando cuenta y herramientas"
command -v aws >/dev/null || { echo "Falta AWS CLI v2"; exit 1; }
command -v openssl >/dev/null || { echo "Falta openssl"; exit 1; }
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
echo "cuenta $ACCOUNT_ID - region $REGION"

if aws ec2 describe-vpcs --region "$REGION" \
     --filters "Name=tag:Name,Values=VPC-$SUF" \
     --query 'Vpcs[0].VpcId' --output text 2>/dev/null | grep -q '^vpc-'; then
  echo "Ya existe una VPC llamada VPC-$SUF. Ejecuta infra/cleanup.sh antes de volver a desplegar."
  exit 1
fi

AZ_A=$(aws ec2 describe-availability-zones --region "$REGION" \
        --query 'AvailabilityZones[0].ZoneName' --output text)
AZ_B=$(aws ec2 describe-availability-zones --region "$REGION" \
        --query 'AvailabilityZones[1].ZoneName' --output text)
echo "zonas: $AZ_A / $AZ_B"

TAGS="Key=Proyecto,Value=$PROYECTO Key=Iniciales,Value=$INICIALES"

# ---------------------------------------------------------------- red
log "1. VPC"
VPC_ID=$(aws ec2 create-vpc --cidr-block 10.10.0.0/16 --region "$REGION" \
  --tag-specifications "ResourceType=vpc,Tags=[{Key=Name,Value=VPC-$SUF},$TAGS]" \
  --query 'Vpc.VpcId' --output text)
aws ec2 modify-vpc-attribute --vpc-id "$VPC_ID" --enable-dns-hostnames
echo "VPC $VPC_ID"

crear_subred() { # nombre cidr az
  aws ec2 create-subnet --vpc-id "$VPC_ID" --cidr-block "$2" --availability-zone "$3" \
    --tag-specifications "ResourceType=subnet,Tags=[{Key=Name,Value=$1},$TAGS]" \
    --query 'Subnet.SubnetId' --output text
}

log "2. Subredes"
SUB_WEB_A=$(crear_subred "subnet-web-a-$SUF" 10.10.1.0/24 "$AZ_A")
SUB_WEB_B=$(crear_subred "subnet-web-b-$SUF" 10.10.2.0/24 "$AZ_B")
SUB_DB_A=$(crear_subred  "subnet-db-a-$SUF"  10.10.3.0/24 "$AZ_A")
SUB_DB_B=$(crear_subred  "subnet-db-b-$SUF"  10.10.4.0/24 "$AZ_B")
aws ec2 modify-subnet-attribute --subnet-id "$SUB_WEB_A" --map-public-ip-on-launch
aws ec2 modify-subnet-attribute --subnet-id "$SUB_WEB_B" --map-public-ip-on-launch
echo "web: $SUB_WEB_A $SUB_WEB_B - db: $SUB_DB_A $SUB_DB_B"

log "3. Internet Gateway y tablas de rutas"
IGW_ID=$(aws ec2 create-internet-gateway \
  --tag-specifications "ResourceType=internet-gateway,Tags=[{Key=Name,Value=IGW-$SUF},$TAGS]" \
  --query 'InternetGateway.InternetGatewayId' --output text)
aws ec2 attach-internet-gateway --vpc-id "$VPC_ID" --internet-gateway-id "$IGW_ID"

RT_PUB=$(aws ec2 create-route-table --vpc-id "$VPC_ID" \
  --tag-specifications "ResourceType=route-table,Tags=[{Key=Name,Value=RT-publica-$SUF},$TAGS]" \
  --query 'RouteTable.RouteTableId' --output text)
aws ec2 create-route --route-table-id "$RT_PUB" \
  --destination-cidr-block 0.0.0.0/0 --gateway-id "$IGW_ID" >/dev/null
aws ec2 associate-route-table --route-table-id "$RT_PUB" --subnet-id "$SUB_WEB_A" >/dev/null
aws ec2 associate-route-table --route-table-id "$RT_PUB" --subnet-id "$SUB_WEB_B" >/dev/null

RT_PRIV=$(aws ec2 create-route-table --vpc-id "$VPC_ID" \
  --tag-specifications "ResourceType=route-table,Tags=[{Key=Name,Value=RT-privada-$SUF},$TAGS]" \
  --query 'RouteTable.RouteTableId' --output text)
aws ec2 associate-route-table --route-table-id "$RT_PRIV" --subnet-id "$SUB_DB_A" >/dev/null
aws ec2 associate-route-table --route-table-id "$RT_PRIV" --subnet-id "$SUB_DB_B" >/dev/null
echo "IGW $IGW_ID - RT $RT_PUB / $RT_PRIV"

# ---------------------------------------------------------------- seguridad
log "4. Security Groups encadenados"
crear_sg() {
  aws ec2 create-security-group --group-name "$1" --description "$2" --vpc-id "$VPC_ID" \
    --tag-specifications "ResourceType=security-group,Tags=[{Key=Name,Value=$1},$TAGS]" \
    --query 'GroupId' --output text
}
SG_ALB=$(crear_sg "alb-sg-$SUF" "HTTP publico hacia el ALB")
SG_WEB=$(crear_sg "web-sg-$SUF" "HTTP solo desde el ALB")
SG_DB=$(crear_sg  "db-sg-$SUF"  "MySQL solo desde la capa web")

aws ec2 authorize-security-group-ingress --group-id "$SG_ALB" \
  --protocol tcp --port 80 --cidr 0.0.0.0/0 >/dev/null
aws ec2 authorize-security-group-ingress --group-id "$SG_WEB" \
  --protocol tcp --port 80 --source-group "$SG_ALB" >/dev/null
aws ec2 authorize-security-group-ingress --group-id "$SG_DB" \
  --protocol tcp --port 3306 --source-group "$SG_WEB" >/dev/null
echo "alb $SG_ALB - web $SG_WEB - db $SG_DB"

# ---------------------------------------------------------------- datos (se lanza primero: tarda)
log "5. RDS Multi-AZ (10-15 min, continua en segundo plano)"
aws rds create-db-subnet-group \
  --db-subnet-group-name "subnet-group-db-$SUF" \
  --db-subnet-group-description "Subredes privadas para db-transversal-$SUF" \
  --subnet-ids "$SUB_DB_A" "$SUB_DB_B" \
  --tags "Key=Name,Value=subnet-group-db-$SUF" "Key=Proyecto,Value=$PROYECTO" \
         "Key=Iniciales,Value=$INICIALES" >/dev/null

DB_PASS="${DB_PASS:-$(openssl rand -base64 32 | tr -dc 'A-Za-z0-9' | cut -c1-16)}"
aws rds create-db-instance \
  --db-instance-identifier "db-transversal-$SUF" \
  --db-instance-class db.t3.micro \
  --engine mysql \
  --master-username admin \
  --master-user-password "$DB_PASS" \
  --allocated-storage 20 --storage-type gp3 \
  --multi-az --no-publicly-accessible \
  --vpc-security-group-ids "$SG_DB" \
  --db-subnet-group-name "subnet-group-db-$SUF" \
  --backup-retention-period 1 \
  --no-deletion-protection \
  --tags "Key=Name,Value=db-transversal-$SUF" "Key=Proyecto,Value=$PROYECTO" \
         "Key=Iniciales,Value=$INICIALES" >/dev/null
echo "db-transversal-$SUF creada en segundo plano"

# ---------------------------------------------------------------- computo
log "6. Launch Template"
AMI=$(aws ssm get-parameter \
        --name /aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64 \
        --region "$REGION" --query 'Parameter.Value' --output text 2>/dev/null || true)
if [ -z "${AMI:-}" ]; then
  AMI=$(aws ec2 describe-images --owners amazon --region "$REGION" \
        --filters "Name=name,Values=al2023-ami-2023.*-x86_64" "Name=state,Values=available" \
        --query 'sort_by(Images,&CreationDate)[-1].ImageId' --output text)
fi
echo "AMI $AMI"
UD_B64=$(base64 < "$UD" | tr -d '\n')

LT_JSON=$(mktemp)
cat > "$LT_JSON" <<JSON
{
  "ImageId": "$AMI",
  "InstanceType": "t3.micro",
  "KeyName": "$KEY_NAME",
  "SecurityGroupIds": ["$SG_WEB"],
  "UserData": "$UD_B64",
  "TagSpecifications": [
    {
      "ResourceType": "instance",
      "Tags": [
        {"Key": "Name", "Value": "web-$SUF"},
        {"Key": "Proyecto", "Value": "$PROYECTO"},
        {"Key": "Iniciales", "Value": "$INICIALES"}
      ]
    }
  ]
}
JSON

LT_ID=$(aws ec2 create-launch-template --launch-template-name "lt-web-$SUF" \
  --version-description "v1" \
  --tag-specifications "ResourceType=launch-template,Tags=[{Key=Name,Value=lt-web-$SUF},$TAGS]" \
  --launch-template-data "file://$LT_JSON" \
  --query 'LaunchTemplate.LaunchTemplateId' --output text)
rm -f "$LT_JSON"
echo "launch template $LT_ID"

log "7. Target Group, ALB y listener"
TG_ARN=$(aws elbv2 create-target-group --name "tg-web-$SUF" \
  --protocol HTTP --port 80 --vpc-id "$VPC_ID" --target-type instance \
  --health-check-path / --health-check-interval-seconds 30 \
  --tags "Key=Name,Value=tg-web-$SUF" "Key=Proyecto,Value=$PROYECTO" \
         "Key=Iniciales,Value=$INICIALES" \
  --query 'TargetGroups[0].TargetGroupArn' --output text)

ALB_ARN=$(aws elbv2 create-load-balancer --name "alb-web-$SUF" \
  --subnets "$SUB_WEB_A" "$SUB_WEB_B" --security-groups "$SG_ALB" \
  --scheme internet-facing --type application \
  --tags "Key=Name,Value=alb-web-$SUF" "Key=Proyecto,Value=$PROYECTO" \
         "Key=Iniciales,Value=$INICIALES" \
  --query 'LoadBalancers[0].LoadBalancerArn' --output text)

aws elbv2 create-listener --load-balancer-arn "$ALB_ARN" \
  --protocol HTTP --port 80 \
  --default-actions Type=forward,TargetGroupArn="$TG_ARN" >/dev/null

ALB_DNS=$(aws elbv2 describe-load-balancers --load-balancer-arns "$ALB_ARN" \
  --query 'LoadBalancers[0].DNSName' --output text)
echo "ALB http://$ALB_DNS/"

log "8. Auto Scaling Group"
aws autoscaling create-auto-scaling-group \
  --auto-scaling-group-name "asg-web-$SUF" \
  --launch-template "LaunchTemplateId=$LT_ID,Version=\$Latest" \
  --min-size 2 --max-size 2 --desired-capacity 2 \
  --vpc-zone-identifier "$SUB_WEB_A,$SUB_WEB_B" \
  --health-check-type ELB --health-check-grace-period 300 \
  --tags "Key=Name,Value=asg-web-$SUF,PropagateAtLaunch=true" \
         "Key=Proyecto,Value=$PROYECTO,PropagateAtLaunch=true" \
         "Key=Iniciales,Value=$INICIALES,PropagateAtLaunch=true"
echo "asg-web-$SUF creado (2 instancias)"

# ---------------------------------------------------------------- almacenamiento
log "9. Bucket S3 como sitio web estatico"
BUCKET="s3-web-transversal-$SUF-$ACCOUNT_ID"
aws s3api create-bucket --bucket "$BUCKET" --region "$REGION" >/dev/null
aws s3api put-bucket-tagging --bucket "$BUCKET" --tagging \
  "TagSet=[{Key=Name,Value=s3-web-transversal-$SUF},{Key=Proyecto,Value=$PROYECTO},{Key=Iniciales,Value=$INICIALES}]"
aws s3api put-public-access-block --bucket "$BUCKET" \
  --public-access-block-configuration \
  "BlockPublicAcls=false,IgnorePublicAcls=false,BlockPublicPolicy=false,RestrictPublicBuckets=false"
aws s3api put-bucket-website --bucket "$BUCKET" \
  --website-configuration '{"IndexDocument":{"Suffix":"index.html"},"ErrorDocument":{"Key":"index.html"}}'
aws s3api put-bucket-policy --bucket "$BUCKET" --policy "$(cat <<POL
{
  "Version": "2012-10-17",
  "Statement": [{
    "Sid": "PublicReadGetObject",
    "Effect": "Allow",
    "Principal": "*",
    "Action": "s3:GetObject",
    "Resource": "arn:aws:s3:::$BUCKET/*"
  }]
}
POL
)"
aws s3 cp "$HTML" "s3://$BUCKET/index.html" --content-type "text/html; charset=utf-8" >/dev/null
S3_URL="http://$BUCKET.s3-website-$REGION.amazonaws.com"
echo "S3 $S3_URL"

# ---------------------------------------------------------------- esperas
log "10. Esperando que la base quede disponible (Multi-AZ)"
aws rds wait db-instance-available --db-instance-identifier "db-transversal-$SUF"
DB_ENDPOINT=$(aws rds describe-db-instances \
  --db-instance-identifier "db-transversal-$SUF" \
  --query 'DBInstances[0].Endpoint.Address' --output text)

log "11. Esperando targets healthy"
for i in $(seq 1 40); do
  ESTADO=$(aws elbv2 describe-target-health --target-group-arn "$TG_ARN" \
    --query 'TargetHealthDescriptions[].TargetHealth.State' --output text 2>/dev/null || echo "")
  if [ -n "$ESTADO" ] && ! echo "$ESTADO" | grep -qv healthy; then
    break
  fi
  sleep 15
done
echo "targets: $ESTADO"

cat > "$ESTADO" <<RESUMEN
EFT CCY0010 - despliegue $(date -u +%Y-%m-%dT%H:%M:%SZ)
cuenta:        $ACCOUNT_ID ($REGION)
vpc:           $VPC_ID
subredes:      $SUB_WEB_A $SUB_WEB_B $SUB_DB_A $SUB_DB_B
sg:            $SG_ALB $SG_WEB $SG_DB
alb:           http://$ALB_DNS/
s3:            $S3_URL
rds endpoint:  $DB_ENDPOINT
rds usuario:   admin
rds password:  $DB_PASS   <-- no subir este archivo al repositorio
RESUMEN

log "Listo"
echo "Sitio por ALB:      http://$ALB_DNS/"
echo "Sitio por S3:       $S3_URL"
echo "RDS endpoint:       $DB_ENDPOINT"
echo "Credenciales en:    $ESTADO (ignorado por git)"
