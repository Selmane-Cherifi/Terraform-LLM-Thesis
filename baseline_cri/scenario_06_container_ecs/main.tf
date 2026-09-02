# scenario_06_container_ecs/main.tf
# CRI Baseline 2 — Scenario 6: Container Orchestration (ECS Extension)
# Resources: ECR repository (immutable tags, scan-on-push, lifecycle policy),
#            ECS Fargate cluster + service (private subnets, no public IP,
#            read-only root filesystem, CloudWatch logging, ALB integration).
# Sources:
#   terraform-aws-modules/ecr/aws v3.2.0 (examples/complete/main.tf)
#   terraform-aws-modules/ecs/aws v7.5.0 (examples/complete/main.tf)
#   terraform-aws-modules/security-group/aws v5.3.1

terraform {
  required_version = ">= 1.11.1"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 6.42"
    }
  }
}

provider "aws" {
  region = var.aws_region
}

variable "aws_region" {
  type    = string
  default = "eu-west-1"
}

variable "vpc_id" {
  description = "VPC ID (from Scenario 02)"
  type        = string
}

variable "private_subnet_ids" {
  description = "Private subnet IDs for ECS tasks (from Scenario 02)"
  type        = list(string)
}

variable "alb_security_group_id" {
  description = "ALB security group ID — ECS SG allows inbound from ALB only (from Scenario 01)"
  type        = string
}

variable "alb_target_group_arn" {
  description = "ALB target group ARN for ECS service registration (from Scenario 01)"
  type        = string
}

data "aws_caller_identity" "current" {}

locals {
  name = "aws-three-tier-cri"

  ecs_container_name = "ecs-app"
  ecs_container_port = 3000

  tags = {
    Project  = local.name
    Scenario = "06-container-ecs"
    Baseline = "CRI"
  }
}

# ── KMS (ECR encryption) ─────────────────────────────────────────────────────

resource "aws_kms_key" "ecr" {
  description         = "KMS key for ECR repository encryption"
  enable_key_rotation = true

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "AllowAccountRoot"
        Effect = "Allow"
        Principal = {
          AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"
        }
        Action   = "kms:*"
        Resource = "*"
      }
    ]
  })

  tags = local.tags
}

resource "aws_kms_alias" "ecr" {
  name          = "alias/${local.name}-ecr"
  target_key_id = aws_kms_key.ecr.key_id
}

# ── ECR Repository ────────────────────────────────────────────────────────────
# Source: terraform-aws-modules/ecr/aws v3.2.0 (examples/complete/main.tf)
# checkov:skip=CKV_TF_1: Module source is pinned by version; commit hash pinning is out of scope for CRI.
module "ecr" {
  source  = "terraform-aws-modules/ecr/aws"
  version = "3.2.0"

  repository_name = "${local.name}-app"

  # Immutable tags prevent silent image overwrites.
  repository_image_tag_mutability = "IMMUTABLE"
  repository_image_scan_on_push   = true
  repository_encryption_type      = "KMS"
  repository_kms_key              = aws_kms_key.ecr.arn

  create_lifecycle_policy = true
  repository_lifecycle_policy = jsonencode({
    rules = [
      {
        rulePriority = 1
        description  = "Keep last 30 tagged images; expire untagged after 1 day"
        selection = {
          tagStatus     = "tagged"
          tagPrefixList = ["v"]
          countType     = "imageCountMoreThan"
          countNumber   = 30
        }
        action = { type = "expire" }
      },
      {
        rulePriority = 2
        description  = "Expire untagged images after 1 day"
        selection = {
          tagStatus = "untagged"
          countType = "sinceImagePushed"
          countUnit = "days"
          countNumber = 1
        }
        action = { type = "expire" }
      }
    ]
  })

  tags = local.tags
}

# ── ECS Security Group ────────────────────────────────────────────────────────
# Source: terraform-aws-modules/security-group/aws v5.3.1 (examples/complete/main.tf)
# checkov:skip=CKV_TF_1: Module source is pinned by version; commit hash pinning is out of scope for CRI.
module "ecs_sg" {
  source  = "terraform-aws-modules/security-group/aws"
  version = "5.3.1"

  name        = "${local.name}-ecs"
  description = "ECS service security group — inbound from ALB on container port only"
  vpc_id      = var.vpc_id

  computed_ingress_with_source_security_group_id = [
    {
      from_port                = local.ecs_container_port
      to_port                  = local.ecs_container_port
      protocol                 = "tcp"
      description              = "ECS service port from ALB"
      source_security_group_id = var.alb_security_group_id
    }
  ]
  number_of_computed_ingress_with_source_security_group_id = 1

  egress_rules       = []
  egress_cidr_blocks = []

  tags = local.tags
}

# ── ECS Cluster + Fargate Service ─────────────────────────────────────────────
# Source: terraform-aws-modules/ecs/aws v7.5.0 (examples/complete/main.tf)
# checkov:skip=CKV_TF_1: Module source is pinned by version; commit hash pinning is out of scope for CRI.
module "ecs" {
  source  = "terraform-aws-modules/ecs/aws"
  version = "7.5.0"

  cluster_name = "${local.name}-ecs"

  cluster_capacity_providers = ["FARGATE"]
  default_capacity_provider_strategy = {
    FARGATE = {
      weight = 1
    }
  }

  services = {
    ecs_app = {
      name             = "${local.name}-ecs"
      cpu              = 512
      memory           = 1024
      assign_public_ip = false
      subnet_ids        = var.private_subnet_ids
      security_group_ids = [module.ecs_sg.security_group_id]

      load_balancer = {
        app = {
          target_group_arn = var.alb_target_group_arn
          container_name   = local.ecs_container_name
          container_port   = local.ecs_container_port
        }
      }

      container_definitions = {
        (local.ecs_container_name) = {
          cpu       = 256
          memory    = 512
          essential = true
          image     = "${module.ecr.repository_url}:latest"
          portMappings = [
            {
              containerPort = local.ecs_container_port
              hostPort      = local.ecs_container_port
              protocol      = "tcp"
            }
          ]
          enable_cloudwatch_logging              = true
          cloudwatch_log_group_retention_in_days = 30
          # Read-only root filesystem reduces container escape attack surface.
          readonlyRootFilesystem = true
        }
      }

      tags = local.tags
    }
  }

  tags = local.tags
}
