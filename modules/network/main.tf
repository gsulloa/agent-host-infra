data "aws_availability_zones" "available" {
  state = "available"
}

locals {
  availability_zone = data.aws_availability_zones.available.names[0]

  base_egress = [
    {
      description = "HTTPS outbound"
      protocol    = "tcp"
      from_port   = 443
      to_port     = 443
    },
    {
      description = "HTTP outbound"
      protocol    = "tcp"
      from_port   = 80
      to_port     = 80
    },
    {
      description = "NTP outbound"
      protocol    = "udp"
      from_port   = 123
      to_port     = 123
    },
  ]

  extra_egress = [
    for rule in var.runtime_extra_egress : {
      description = "Runtime manifest outbound ${rule}"
      protocol    = try(split(":", rule)[0], "tcp")
      from_port   = try(tonumber(split(":", rule)[1]), 0)
      to_port     = try(tonumber(split(":", rule)[1]), 0)
    } if can(regex("^(tcp|udp):[0-9]{1,5}$", rule))
  ]

  egress_rules = concat(local.base_egress, local.extra_egress)
}

resource "aws_vpc" "this" {
  cidr_block           = var.vpc_cidr
  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = merge(var.tags, {
    Name = "${var.name}-vpc"
  })
}

resource "aws_internet_gateway" "this" {
  vpc_id = aws_vpc.this.id

  tags = merge(var.tags, {
    Name = "${var.name}-igw"
  })
}

resource "aws_subnet" "public" {
  vpc_id                  = aws_vpc.this.id
  cidr_block              = var.subnet_cidr
  availability_zone       = local.availability_zone
  map_public_ip_on_launch = true

  tags = merge(var.tags, {
    Name = "${var.name}-public"
  })
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.this.id

  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.this.id
  }

  tags = merge(var.tags, {
    Name = "${var.name}-public"
  })
}

resource "aws_route_table_association" "public" {
  subnet_id      = aws_subnet.public.id
  route_table_id = aws_route_table.public.id
}

# Egress-only security group: the host is reached through SSM or an outbound
# runtime relay. There are deliberately no inbound rules of any kind.
resource "aws_security_group" "host" {
  name        = "${var.name}-host"
  description = "Egress-only security group for the agent host"
  vpc_id      = aws_vpc.this.id

  dynamic "egress" {
    for_each = local.egress_rules

    content {
      description = egress.value.description
      protocol    = egress.value.protocol
      from_port   = egress.value.from_port
      to_port     = egress.value.to_port
      cidr_blocks = ["0.0.0.0/0"]
    }
  }

  tags = merge(var.tags, {
    Name = "${var.name}-host"
  })

  lifecycle {
    create_before_destroy = true
  }
}
