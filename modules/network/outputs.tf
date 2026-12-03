output "vpc_id" {
  description = "Dedicated VPC id."
  value       = aws_vpc.this.id
}

output "subnet_id" {
  description = "Single public subnet id."
  value       = aws_subnet.public.id
}

output "availability_zone" {
  description = "Availability zone used by the subnet."
  value       = aws_subnet.public.availability_zone
}

output "security_group_id" {
  description = "Egress-only host security group id."
  value       = aws_security_group.host.id
}
