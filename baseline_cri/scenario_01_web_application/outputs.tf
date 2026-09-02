output "app_security_group_id" {
  description = "Security group ID for the application tier"
  value       = module.app_sg.security_group_id
}

output "db_security_group_id" {
  description = "Security group ID for the database tier (if created)"
  value       = module.db_sg.security_group_id
}

output "alb_security_group_id" {
  description = "ALB security group ID"
  value       = try(module.alb.security_group_id, "")
}

output "alb_target_group_arn" {
  description = "ALB target group ARN for the app ASG"
  value       = try(module.alb.target_groups["app_asg"].arn, "")
}
