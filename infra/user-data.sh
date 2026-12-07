#!/bin/bash
# user-data de las instancias web del ASG (Amazon Linux 2023)
dnf install -y httpd
echo '<h1>VPC-mh transversal web</h1>' > /var/www/html/index.html
systemctl enable --now httpd
