output "db_instance_arn" {
  description = "RDS DB instance ARN"
  value       = module.db.db_instance_arn
}

output "db_endpoint" {
  description = "RDS endpoint address"
  value       = module.db.db_instance_endpoint
}

output "db_security_group_id" {
  description = "Database security group id"
  value       = module.db_sg.security_group_id
}
