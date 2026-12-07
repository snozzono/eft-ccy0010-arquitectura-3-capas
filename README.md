# EFT CCY0010 — Arquitectura cloud de 3 capas (AWS)

Proyecto de la **Evaluación Final Transversal** de Soluciones Cloud (CCY0010), DuocUC.
Sitio web desplegado sobre una arquitectura de tres capas en AWS Academy: red segmentada en
dos zonas de disponibilidad, capa web balanceada y escalable, base de datos relacional
Multi-AZ en subredes privadas y almacenamiento de objetos para el contenido estático.

| Dato | Valor |
|---|---|
| Estudiante | Martín Higuera (MH) |
| Sección | 002D |
| Docente | Sandra Andrea Henríquez Catalán |
| Cuenta AWS Academy | Sandbox del curso (Learner Lab) |
| Región | us-east-1 |
| Convención de nombres | sufijo `-mh` / `-MH` en el `Name` de cada recurso |

## Arquitectura

> El diagrama editable está en `diagrama/arquitectura-EFT-mh.drawio`
> (abrir con [diagrams.net](https://app.diagrams.net) o la app de escritorio y exportar a PNG).

Flujo de una solicitud:

1. El usuario resuelve el DNS del ALB y envía HTTP 80.
2. El Internet Gateway entrega el tráfico al Application Load Balancer, que vive en las
   subredes públicas de `us-east-1a` y `us-east-1b`.
3. El listener HTTP 80 del ALB forwardea al Target Group `tg-web-mh`, que tiene dos
   instancias EC2 `t3.micro` con Apache httpd registradas y healthy.
4. Las instancias consultan Amazon RDS for MySQL por el puerto 3306. La base está en las
   subredes privadas, en modo Multi-AZ, sin acceso público.
5. El contenido estático se publica desde el bucket S3 configurado como sitio web; la
   página del ALB enlaza a ese endpoint.

## Recursos desplegados

| Capa | Recurso | Nombre | Configuración |
|---|---|---|---|
| Red | VPC | `VPC-mh` | 10.10.0.0/16, DNS hostnames habilitado |
| Red | Subred pública A | `subnet-web-a-mh` | 10.10.1.0/24, us-east-1a, IP pública automática |
| Red | Subred pública B | `subnet-web-b-mh` | 10.10.2.0/24, us-east-1b, IP pública automática |
| Red | Subred privada A | `subnet-db-a-mh` | 10.10.3.0/24, us-east-1a, sin IP pública |
| Red | Subred privada B | `subnet-db-b-mh` | 10.10.4.0/24, us-east-1b, sin IP pública |
| Red | Internet Gateway | `IGW-mh` | adjunto a la VPC |
| Red | Tabla de rutas pública | `RT-publica-mh` | 0.0.0.0/0 → IGW |
| Red | Tabla de rutas privada | `RT-privada-mh` | solo ruta local (sin NAT) |
| Seguridad | Security Group ALB | `alb-sg-mh` | TCP 80 desde 0.0.0.0/0 |
| Seguridad | Security Group web | `web-sg-mh` | TCP 80 solo desde `alb-sg-mh` |
| Seguridad | Security Group BD | `db-sg-mh` | TCP 3306 solo desde `web-sg-mh` |
| Cómputo | Launch Template | `lt-web-mh` | Amazon Linux 2023, t3.micro, key pair `vockey`, user-data con httpd |
| Cómputo | Target Group | `tg-web-mh` | HTTP 80, health check `/` |
| Cómputo | Load Balancer | `alb-web-mh` | internet-facing, 2 AZ, listener 80 |
| Cómputo | Auto Scaling Group | `asg-web-mh` | 2/2/2, health check ELB, grace 300 s |
| Datos | DB Subnet Group | `subnet-group-db-mh` | subredes privadas A y B |
| Datos | RDS MySQL | `db-transversal-mh` | MySQL 8.x, db.t3.micro, 20 GiB gp3, Multi-AZ, sin acceso público |
| Almacenamiento | Bucket S3 | `s3-web-transversal-mh` | sitio web estático, `index.html`, lectura pública de objetos |

### Etiquetado

Todos los recursos llevan las tres etiquetas obligatorias:

```
Name      = <nombre del recurso con -mh / -MH>
Proyecto  = EFT-CCY0010
Iniciales = MH
```

## Seguridad

- Los Security Groups se encadenan **por referencia**, no por rango de IP: Internet → ALB →
  instancias → base de datos. Ninguna instancia ni la base reciben tráfico directo.
- La capa de datos vive en subredes privadas sin ruta a Internet y sin NAT Gateway.
- El bucket S3 tiene Block Public Access desactivado únicamente para permitir la política
  `PublicReadGetObject`, que concede solo `s3:GetObject` sobre los objetos del bucket.
- No hay credenciales, contraseñas ni claves de acceso en el repositorio. La contraseña de
  RDS se genera en tiempo de despliegue y se guarda fuera del control de versiones.

## Cómo desplegar

Requisitos: AWS CLI v2 configurada con credenciales del Learner Lab, `bash` y `openssl`.

```bash
# opción rápida: crea todo con los nombres y etiquetas del informe
bash infra/deploy.sh
```

El script imprime al final la URL del ALB y el endpoint del sitio S3. La creación de la
instancia RDS Multi-AZ es la parte más lenta (10 a 15 minutos).

Para destruir todo y no dejar cargos:

```bash
bash infra/cleanup.sh
```

Los pasos manuales equivalentes, con los valores exactos de cada recurso, están en
`docs/montaje.md`.

## Verificación

| Prueba | Cómo | Resultado esperado |
|---|---|---|
| Sitio por ALB | `curl -I http://<dns-del-alb>/` | `HTTP/1.1 200 OK` |
| Sitio por S3 | `curl -I http://<bucket>.s3-website-us-east-1.amazonaws.com/` | `HTTP/1.1 200 OK` |
| Targets | Target Group → Targets | 2 targets `healthy` en el puerto 80 |
| Escalamiento | Auto Scaling Group | 2/2/2, instancias `InService` |
| Base de datos | RDS | `Available`, Multi-AZ `Yes`, público `No` |

## Costos

El modelo es de pago por uso. Los servicios que más pesan en esta arquitectura son la
instancia RDS Multi-AZ (duplica el costo de cómputo de la base por la standby), las dos
instancias EC2, el ALB por hora y LCU, y el almacenamiento junto con la transferencia de S3.
Las palancas de optimización son right-sizing, mantener el ASG en el mínimo, retención de
backups acotada, lifecycle policies en S3 y CloudFront para reducir la salida de datos.

## Continuidad

| Mecanismo | Cubre | RPO / RTO |
|---|---|---|
| RDS Multi-AZ | falla de AZ o de la instancia primaria | RPO ~0 / RTO 1–2 min |
| Backup automático (1 día) | error lógico dentro de la ventana | RPO minutos / RTO 20–40 min |
| Snapshot manual | copia de referencia fuera de la ventana | RTO 20–40 min |
| Versioning de S3 | borrado o sobrescritura de objetos | RPO ~0 / RTO minutos |

## Estructura

```
.
├── README.md
├── infra/
│   ├── deploy.sh        # despliegue completo con AWS CLI
│   ├── cleanup.sh       # eliminación ordenada de los recursos
│   └── user-data.sh     # script de arranque de las instancias web
├── web/
│   └── index.html       # sitio estático publicado en S3
├── diagrama/
│   └── arquitectura-EFT-mh.drawio
└── docs/
    └── montaje.md       # pasos manuales por consola + checklist del día de la defensa
```
