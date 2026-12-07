#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Elimina en orden todos los recursos del despliegue EFT CCY0010.
# Uso: bash infra/cleanup.sh
# ---------------------------------------------------------------------------
set -uo pipefail

REGION="${AWS_REGION:-us-east-1}"
SUF="mh"
echo "Eliminando recursos de EFT CCY0010 en $REGION (sufijo -$SUF)"

echo "== 1. Auto Scaling Group =="
aws autoscaling delete-auto-scaling-group --auto-scaling-group-name "asg-web-$SUF" \
  --force-delete 2>/dev/null && echo "asg eliminado"

echo "== 2. Load Balancer y Target Group =="
ALB_ARN=$(aws elbv2 describe-load-balancers --names "alb-web-$SUF" \
  --query 'LoadBalancers[0].LoadBalancerArn' --output text 2>/dev/null)
if [ -n "${ALB_ARN:-}" ] && [ "$ALB_ARN" != "None" ]; then
  aws elbv2 delete-load-balancer --load-balancer-arn "$ALB_ARN" && echo "alb eliminado"
  sleep 30
fi
TG_ARN=$(aws elbv2 describe-target-groups --names "tg-web-$SUF" \
  --query 'TargetGroups[0].TargetGroupArn' --output text 2>/dev/null)
if [ -n "${TG_ARN:-}" ] && [ "$TG_ARN" != "None" ]; then
  aws elbv2 delete-target-group --target-group-arn "$TG_ARN" && echo "tg eliminado"
fi

echo "== 3. Launch Template =="
aws ec2 delete-launch-template --launch-template-name "lt-web-$SUF" 2>/dev/null && echo "lt eliminado"

echo "== 4. RDS (puede tardar varios minutos) =="
aws rds delete-db-instance --db-instance-identifier "db-transversal-$SUF" \
  --skip-final-snapshot --delete-automated-backups >/dev/null 2>&1 \
  && aws rds wait db-instance-deleted --db-instance-identifier "db-transversal-$SUF" \
  && echo "rds eliminada"
aws rds delete-db-subnet-group --db-subnet-group-name "subnet-group-db-$SUF" 2>/dev/null \
  && echo "subnet group eliminado"

echo "== 5. Bucket S3 =="
BUCKETS=$(aws s3api list-buckets \
  --query "Buckets[?starts_with(Name,'s3-web-transversal-$SUF')].Name" --output text 2>/dev/null)
for B in $BUCKETS; do
  aws s3 rb "s3://$B" --force >/dev/null && echo "bucket $B eliminado"
done

echo "== 6. Red =="
VPC_ID=$(aws ec2 describe-vpcs --region "$REGION" \
  --filters "Name=tag:Name,Values=VPC-$SUF" \
  --query 'Vpcs[0].VpcId' --output text 2>/dev/null)
if [ -z "${VPC_ID:-}" ] || [ "$VPC_ID" = "None" ]; then
  echo "no hay VPC-$SUF, nada mas que borrar"
  exit 0
fi

for SG in $(aws ec2 describe-security-groups --filters "Name=vpc-id,Values=$VPC_ID" \
              "Name=group-name,Values=alb-sg-$SUF,web-sg-$SUF,db-sg-$SUF" \
              --query 'SecurityGroups[].GroupId' --output text); do
  aws ec2 delete-security-group --group-id "$SG" 2>/dev/null && echo "sg $SG eliminado"
done

for SN in $(aws ec2 describe-subnets --filters "Name=vpc-id,Values=$VPC_ID" \
              --query 'Subnets[].SubnetId' --output text); do
  aws ec2 delete-subnet --subnet-id "$SN" 2>/dev/null && echo "subnet $SN eliminada"
done

for RT in $(aws ec2 describe-route-tables --filters "Name=vpc-id,Values=$VPC_ID" \
              --query 'RouteTables[?length(Associations[?Main==`true`])==`0`].RouteTableId' --output text); do
  aws ec2 delete-route-table --route-table-id "$RT" 2>/dev/null && echo "rt $RT eliminada"
done

IGW=$(aws ec2 describe-internet-gateways --filters "Name=attachment.vpc-id,Values=$VPC_ID" \
        --query 'InternetGateways[0].InternetGatewayId' --output text 2>/dev/null)
if [ -n "${IGW:-}" ] && [ "$IGW" != "None" ]; then
  aws ec2 detach-internet-gateway --internet-gateway-id "$IGW" --vpc-id "$VPC_ID"
  aws ec2 delete-internet-gateway --internet-gateway-id "$IGW" && echo "igw eliminado"
fi

aws ec2 delete-vpc --vpc-id "$VPC_ID" && echo "vpc $VPC_ID eliminada"
rm -f "$(dirname "$0")/../.estado-despliegue.txt"
echo "Listo: no quedan recursos del proyecto."
