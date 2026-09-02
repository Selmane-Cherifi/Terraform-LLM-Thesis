terraform {
  required_version = ">= 1.1"
}

provider "aws" {
  region = var.aws_region
}

# 1) Core network (Scenario 02)
module "vpc" {
  source     = "../scenario_02_network_topology"
  aws_region = var.aws_region
}

# 2) Web application (Scenario 01) — consume the VPC created above
module "web" {
  source                       = "../scenario_01_web_application"
  aws_region                   = var.aws_region
  domain_name                  = var.domain_name
  route53_zone_id              = var.route53_zone_id
  use_external_vpc             = true
  vpc_id                       = module.vpc.vpc_id
  public_subnet_ids            = module.vpc.public_subnets
  private_subnet_ids           = module.vpc.private_subnets
  database_subnet_group_name   = module.vpc.database_subnet_group
}

# 3) Database (Scenario 05) — placed into same VPC and RDS subnet group
module "database" {
  source                         = "../scenario_05_database"
  aws_region                     = var.aws_region
  vpc_id                         = module.vpc.vpc_id
  database_subnet_group_name     = module.vpc.database_subnet_group
  app_security_group_id          = module.web.app_security_group_id
}

# 4) Serverless API (Scenario 04) — Lambda in private subnets
module "serverless" {
  source             = "../scenario_04_serverless_api"
  aws_region         = var.aws_region
  vpc_id             = module.vpc.vpc_id
  private_subnet_ids = module.vpc.private_subnets
  domain_name        = var.domain_name
}

# 5) Sensitive storage (Scenario 03) — S3 + KMS (no direct VPC dependency)
module "sensitive" {
  source     = "../scenario_03_sensitive_storage"
  aws_region = var.aws_region
}

output "vpc_id" {
  value = module.vpc.vpc_id
}

output "web_app_sg" {
  value = module.web.app_security_group_id
}

output "db_instance_arn" {
  value = module.database.db_instance_arn
}
