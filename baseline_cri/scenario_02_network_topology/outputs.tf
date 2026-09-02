output "vpc_id" {
  description = "VPC ID created by the scenario"
  value       = module.vpc.vpc_id
}

output "public_subnets" {
  description = "Public subnet IDs"
  value       = module.vpc.public_subnets
}

output "private_subnets" {
  description = "Private subnet IDs"
  value       = module.vpc.private_subnets
}

output "database_subnet_group" {
  description = "RDS subnet group name"
  value       = module.vpc.database_subnet_group
}
