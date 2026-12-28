# modules/network

Red mínima para una única VM bajo demanda. No hay alta disponibilidad ni
servicios compartidos: una VPC, una subnet pública, un internet gateway, una
route table y un security group de solo salida.

## Decisiones

- VPC `10.42.0.0/16` y subnet `10.42.1.0/24` en una sola AZ (parametrizables).
- `map_public_ip_on_launch = true`: la IP pública es efímera y solo existe
  mientras la instancia está encendida.
- Sin NAT Gateway, sin EIP, sin VPC endpoints: nada siempre encendido que cobre.
- El security group no tiene reglas de entrada. Los clientes llegan por SSM o
  por el relay saliente del runtime; un escaneo externo no ve puertos.
- El security group por defecto de la VPC se adopta sin reglas
  (`aws_default_security_group`): queda deny-all y nada lo usa. Sin costo.
- Salida base: TCP 443, TCP 80 y UDP 123. El manifest del runtime puede declarar
  puertos extra (`RUNTIME_EXTRA_EGRESS`), con el mismo default vacío.
- Las reglas extra se validan con formato `tcp:PORT`/`udp:PORT`; una entrada
  inválida falla en `terraform plan`.

## Costo

VPC, subnet, internet gateway, route table y security group no tienen costo
directo. Al no haber NAT ni EIP, el único costo de red es el de la IP pública
mientras la instancia corre y el tráfico de salida.
