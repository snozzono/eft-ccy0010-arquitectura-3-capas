# Montaje manual por consola

Pasos equivalentes a `infra/deploy.sh`, por si preferís hacerlo a mano o algo falla en el
script. Región `us-east-1`, sufijo `-mh`, etiquetas `Proyecto=EFT-CCY0010` e `Iniciales=MH`
en **todos** los recursos.

## Parámetros

| Parámetro | Valor |
|---|---|
| VPC CIDR | 10.10.0.0/16 |
| Subred pública A | 10.10.1.0/24 · us-east-1a |
| Subred pública B | 10.10.2.0/24 · us-east-1b |
| Subred privada A | 10.10.3.0/24 · us-east-1a |
| Subred privada B | 10.10.4.0/24 · us-east-1b |
| AMI | Amazon Linux 2023 (kernel default, x86_64) |
| Tipo de instancia | t3.micro |
| Key pair | vockey |
| RDS | MySQL, db.t3.micro, 20 GiB gp3, Multi-AZ, sin acceso público |

## 1. Red

1. **VPC** → Crear VPC → *VPC y más*: nombre `VPC-mh`, CIDR `10.10.0.0/16`, sin NAT
   Gateway (elegir *Ninguno*), DNS hostnames habilitado.
2. **Subredes** → crear las cuatro de la tabla, una por AZ. En las dos públicas:
   *Acciones → Editar configuración de subred → Habilitar asignación automática de IP pública*.
   En las privadas dejarlo deshabilitado.
3. **Internet Gateway** `IGW-mh` → asociar a `VPC-mh`.
4. **Tablas de rutas**: `RT-publica-mh` con `0.0.0.0/0 → IGW-mh`, asociada a las dos subredes
   públicas (editar rutas principales explícitas). `RT-privada-mh` solo con la ruta local,
   asociada a las dos subredes privadas.

## 2. Security Groups

| Grupo | Regla de entrada |
|---|---|
| `alb-sg-mh` | HTTP 80 desde `0.0.0.0/0` |
| `web-sg-mh` | HTTP 80 desde el grupo `alb-sg-mh` |
| `db-sg-mh` | MySQL 3306 desde el grupo `web-sg-mh` |

Al elegir el origen, seleccionar **Security Group** en lugar de una IP: así las reglas
quedan encadenadas por referencia y no por rango.

## 3. Base de datos

1. **RDS → Grupos de subredes** → `subnet-group-db-mh` con las dos subredes privadas.
2. **Crear base de datos** → MySQL → *Producción* o *Configuración estándar*:
   - Identificador `db-transversal-mh`, usuario `admin`, contraseña propia (no la subas al repo).
   - Clase `db.t3.micro`, almacenamiento 20 GiB gp3.
   - **Multi-AZ: sí**. **Acceso público: no**.
   - VPC `VPC-mh`, grupo de subredes `subnet-group-db-mh`, SG `db-sg-mh`.
   - Retención de backups: 1 día.
3. La creación Multi-AZ tarda 10 a 15 minutos: lanzarla primero y seguir con el cómputo.

## 4. Cómputo

1. **Launch Template** `lt-web-mh`: Amazon Linux 2023, `t3.micro`, key pair `vockey`, SG
   `web-sg-mh`, sin almacenamiento extra. En *Datos de usuario* pegar el contenido de
   `infra/user-data.sh`.
2. **Target Group** `tg-web-mh`: tipo *Instances*, HTTP 80, VPC `VPC-mh`, health check `/`.
3. **Load Balancer** `alb-web-mh`: *Application*, internet-facing, las dos subredes públicas,
   SG `alb-sg-mh`, listener HTTP 80 → `tg-web-mh`.
4. **Auto Scaling Group** `asg-web-mh`: usar el launch template, capacidad 2/2/2, las dos
   subredes públicas, *Comprobación de estado* ELB, periodo de gracia 300 s.

## 5. S3

1. Bucket `s3-web-transversal-mh` (o con el ID de cuenta al final si el nombre está tomado),
   región us-east-1.
2. *Propiedades → Alojamiento de sitios web estáticos*: habilitar, `index.html` como índice y
   como documento de error.
3. *Permisos → Bloquear acceso público*: desactivar las cuatro opciones (necesario para el
   sitio público).
4. Política del bucket:

```json
{
  "Version": "2012-10-17",
  "Statement": [{
    "Sid": "PublicReadGetObject",
    "Effect": "Allow",
    "Principal": "*",
    "Action": "s3:GetObject",
    "Resource": "arn:aws:s3:::NOMBRE-DEL-BUCKET/*"
  }]
}
```

5. Subir `web/index.html` con tipo de contenido `text/html`.

## 6. Verificación

```bash
curl -I http://<dns-del-alb>/                                     # 200 OK
curl -I http://<bucket>.s3-website-us-east-1.amazonaws.com/       # 200 OK
aws elbv2 describe-target-health --target-group-arn <arn>         # 2 healthy
aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names asg-web-mh
aws rds describe-db-instances --db-instance-identifier db-transversal-mh \
  --query 'DBInstances[0].{Estado:DBInstanceStatus,MultiAZ:MultiAZ,Publico:PubliclyAccessible}'
```

## 7. Si algo falla

| Síntoma | Causa habitual | Solución |
|---|---|---|
| ALB devuelve 502/503 | instancias no pasan el health check | revisar SG `web-sg-mh`, que httpd esté activo y el path `/` |
| ALB devuelve 504 | SG del ALB sin la regla 80 o subred equivocada | revisar listener y asociación de subredes |
| Instancias en `Pending` eterno | límite de vCPU del lab | pedir aumento o reducir a una instancia temporalmente |
| RDS no crea | límite de instancias o clase no permitida | usar `db.t3.micro` y verificar la cuota del lab |
| Sitio S3 devuelve 403 | Block Public Access activo o política mal escrita | desactivar las cuatro opciones y revisar el ARN |
| `az` no permite la subred | CIDR superpuesto | las cuatro subredes deben ser distintas dentro de 10.10.0.0/16 |
