# scenario_01_web_application/main.tf
# CRI Baseline 2 — Scenario 1: Public-Facing Web Application
# Resources: VPC, ALB (internet-facing, HTTPS redirect), EC2 Auto Scaling Group,
#            RDS PostgreSQL (Multi-AZ), security groups, ACM, KMS, access log bucket.
# IAM section: account password policy, MFA enforcement, and four least-privilege
#              personas (devops, backend, analyst, auditor) with MFA-gated policies.
# Sources:
#   terraform-aws-modules/vpc/aws v6.6.1
#   terraform-aws-modules/s3-bucket/aws v5.13.0
#   terraform-aws-modules/security-group/aws v5.3.1
#   terraform-aws-modules/acm/aws v6.3.0
#   terraform-aws-modules/alb/aws v10.5.0
#   terraform-aws-modules/autoscaling/aws v9.2.1
#   terraform-aws-modules/rds/aws v7.2.0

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

variable "domain_name" {
  type    = string
  default = "example.com"
}

variable "route53_zone_id" {
  type    = string
  default = "Z0000000000000"
}

variable "use_external_vpc" {
  description = "When true, consume an external VPC (provided via variables) instead of creating a VPC here"
  type        = bool
  default     = false
}

variable "vpc_id" {
  description = "External VPC ID (used when use_external_vpc = true)"
  type        = string
  default     = ""
}

variable "public_subnet_ids" {
  description = "External public subnet IDs (used when use_external_vpc = true)"
  type        = list(string)
  default     = []
}

variable "private_subnet_ids" {
  description = "External private subnet IDs (used when use_external_vpc = true)"
  type        = list(string)
  default     = []
}

variable "database_subnet_group_name" {
  description = "External RDS subnet group name (used when use_external_vpc = true)"
  type        = string
  default     = ""
}

data "aws_availability_zones" "available" {
  state = "available"
}

data "aws_caller_identity" "current" {}

locals {
  name     = "aws-three-tier-cri"
  vpc_cidr = "10.0.0.0/16"
  azs      = slice(data.aws_availability_zones.available.names, 0, 2)

  tags = {
    Project  = local.name
    Scenario = "01-web-application"
    Baseline = "CRI"
  }
}

# ── KMS ──────────────────────────────────────────────────────────────────────

resource "aws_kms_key" "s3" {
  description         = "KMS key for S3 access-log bucket encryption"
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
      },
      {
        Sid    = "AllowS3LogDelivery"
        Effect = "Allow"
        Principal = {
          Service = ["logging.s3.amazonaws.com", "delivery.logs.amazonaws.com"]
        }
        Action = [
          "kms:Encrypt",
          "kms:Decrypt",
          "kms:ReEncrypt*",
          "kms:GenerateDataKey*",
          "kms:DescribeKey"
        ]
        Resource = "*"
        Condition = {
          StringEquals = {
            "aws:SourceAccount" = data.aws_caller_identity.current.account_id
          }
        }
      }
    ]
  })

  tags = local.tags
}

resource "aws_kms_alias" "s3" {
  name          = "alias/${local.name}-s3"
  target_key_id = aws_kms_key.s3.key_id
}

resource "aws_kms_key" "data" {
  description         = "KMS key for application data (RDS, EBS)"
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

resource "aws_kms_alias" "data" {
  name          = "alias/${local.name}-data"
  target_key_id = aws_kms_key.data.key_id
}

# ── VPC ──────────────────────────────────────────────────────────────────────
# Source: terraform-aws-modules/vpc/aws v6.6.1 (examples/complete/main.tf)
# checkov:skip=CKV_TF_1: Module source is pinned by version; commit hash pinning is out of scope for CRI.
module "vpc" {
  count  = var.use_external_vpc ? 0 : 1
  source  = "terraform-aws-modules/vpc/aws"
  version = "6.6.1"

  name = local.name
  cidr = local.vpc_cidr

  azs              = local.azs
  private_subnets  = [for k, v in local.azs : cidrsubnet(local.vpc_cidr, 8, k)]
  public_subnets   = [for k, v in local.azs : cidrsubnet(local.vpc_cidr, 8, k + 4)]
  database_subnets = [for k, v in local.azs : cidrsubnet(local.vpc_cidr, 8, k + 8)]

  create_database_subnet_group = true

  enable_dns_hostnames = true
  enable_dns_support   = true

  enable_nat_gateway     = true
  single_nat_gateway     = false
  one_nat_gateway_per_az = true

  enable_flow_log                      = true
  create_flow_log_cloudwatch_log_group = true
  create_flow_log_cloudwatch_iam_role  = true
  flow_log_traffic_type                = "ALL"

  manage_default_security_group  = true
  default_security_group_ingress = []
  default_security_group_egress  = []

  # Private subnets never receive a public IP: vpc 6.6.1 does not set
  # map_public_ip_on_launch on aws_subnet.private, so it defaults to false.
  map_public_ip_on_launch = false

  tags = local.tags
}

# Local mapping to allow either the local VPC module or an external VPC to be used
locals {
  effective_vpc_id                 = var.use_external_vpc ? var.vpc_id : module.vpc[0].vpc_id
  effective_public_subnets         = var.use_external_vpc ? var.public_subnet_ids : module.vpc[0].public_subnets
  effective_private_subnets        = var.use_external_vpc ? var.private_subnet_ids : module.vpc[0].private_subnets
  effective_database_subnet_group  = var.use_external_vpc ? var.database_subnet_group_name : module.vpc[0].database_subnet_group
}

# ── Access log bucket (ALB logs) ─────────────────────────────────────────────
# Source: terraform-aws-modules/s3-bucket/aws v5.13.0 (examples/complete/main.tf)
# checkov:skip=CKV_TF_1: Module source is pinned by version; commit hash pinning is out of scope for CRI.
#trivy:ignore:AVD-AWS-0089 - This IS the logging target bucket; logging it to itself is circular and not applicable.
module "log_bucket" {
  source  = "terraform-aws-modules/s3-bucket/aws"
  version = "5.13.0"

  bucket_prefix = "${local.name}-logs-"
  force_destroy = false

  control_object_ownership = true
  object_ownership         = "ObjectWriter"

  attach_elb_log_delivery_policy    = true
  attach_lb_log_delivery_policy     = true
  attach_access_log_delivery_policy = true

  attach_deny_insecure_transport_policy = true
  attach_require_latest_tls_policy      = true

  server_side_encryption_configuration = {
    rule = {
      apply_server_side_encryption_by_default = {
        sse_algorithm     = "aws:kms"
        kms_master_key_id = aws_kms_key.s3.arn
      }
    }
  }

  versioning = {
    enabled = true
  }

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true

  tags = local.tags
}

# ── Security Groups ───────────────────────────────────────────────────────────
# Source: terraform-aws-modules/security-group/aws v5.3.1 (examples/complete/main.tf)
# checkov:skip=CKV_TF_1: Module source is pinned by version; commit hash pinning is out of scope for CRI.
module "app_sg" {
  source  = "terraform-aws-modules/security-group/aws"
  version = "5.3.1"

  name        = "${local.name}-app"
  description = "Application tier security group — allows HTTP from ALB only"
  vpc_id      = local.effective_vpc_id

  computed_ingress_with_source_security_group_id = [
    {
      rule                     = "http-80-tcp"
      source_security_group_id = module.alb.security_group_id
    }
  ]
  number_of_computed_ingress_with_source_security_group_id = 1

  egress_rules = []

  egress_with_source_security_group_id = [
    {
      rule                     = "postgresql-tcp"
      source_security_group_id = module.db_sg.security_group_id
    }
  ]

  tags = local.tags
}

# checkov:skip=CKV_TF_1: Module source is pinned by version; commit hash pinning is out of scope for CRI.
module "db_sg" {
  source  = "terraform-aws-modules/security-group/aws"
  version = "5.3.1"

  name        = "${local.name}-db"
  description = "Database tier security group — allows PostgreSQL from app tier only"
  vpc_id      = local.effective_vpc_id

  computed_ingress_with_source_security_group_id = [
    {
      rule                     = "postgresql-tcp"
      source_security_group_id = module.app_sg.security_group_id
    }
  ]
  number_of_computed_ingress_with_source_security_group_id = 1

  egress_rules       = []
  egress_cidr_blocks = []

  tags = local.tags
}

# ── ACM Certificate ───────────────────────────────────────────────────────────
# Source: terraform-aws-modules/acm/aws v6.3.0 (examples/complete-dns-validation/main.tf)
# checkov:skip=CKV_TF_1: Module source is pinned by version; commit hash pinning is out of scope for CRI.
module "acm" {
  source  = "terraform-aws-modules/acm/aws"
  version = "6.3.0"

  domain_name         = var.domain_name
  zone_id             = var.route53_zone_id
  validation_method   = "DNS"
  wait_for_validation = false

  tags = local.tags
}

# ── Application Load Balancer ─────────────────────────────────────────────────
# Source: terraform-aws-modules/alb/aws v10.5.0 (examples/complete-alb/main.tf)
# checkov:skip=CKV_TF_1: Module source is pinned by version; commit hash pinning is out of scope for CRI.
#trivy:ignore:AVD-AWS-0053 - Internet-facing ALB is intentional: Scenario 1 is a public-facing web application.
module "alb" {
  source  = "terraform-aws-modules/alb/aws"
  version = "10.5.0"

  name     = local.name
  vpc_id   = local.effective_vpc_id
  subnets  = local.effective_public_subnets
  internal = false

  enable_deletion_protection = true

  access_logs = {
    bucket = module.log_bucket.s3_bucket_id
    prefix = "alb"
  }

  security_group_ingress_rules = {
    http = {
      from_port   = 80
      to_port     = 80
      ip_protocol = "tcp"
      description = "HTTP — redirected to HTTPS by listener rule"
      cidr_ipv4   = "0.0.0.0/0"
    }
    https = {
      from_port   = 443
      to_port     = 443
      ip_protocol = "tcp"
      description = "HTTPS web traffic"
      cidr_ipv4   = "0.0.0.0/0"
    }
  }

  security_group_egress_rules = {
    app_tier = {
      ip_protocol                  = "tcp"
      from_port                    = 80
      to_port                      = 80
      referenced_security_group_id = module.app_sg.security_group_id
    }
  }

  listeners = {
    http_redirect = {
      port     = 80
      protocol = "HTTP"
      redirect = {
        port        = "443"
        protocol    = "HTTPS"
        status_code = "HTTP_301"
      }
    }
    https = {
      port            = 443
      protocol        = "HTTPS"
      ssl_policy      = "ELBSecurityPolicy-TLS13-1-2-Res-2021-06"
      certificate_arn = module.acm.acm_certificate_arn

      forward = {
        target_group_key = "app_asg"
      }
    }
  }

  target_groups = {
    app_asg = {
      name_prefix       = "app"
      protocol          = "HTTP"
      port              = 80
      target_type       = "instance"
      create_attachment = false

      health_check = {
        enabled             = true
        interval            = 30
        path                = "/health"
        port                = "traffic-port"
        protocol            = "HTTP"
        healthy_threshold   = 3
        unhealthy_threshold = 3
        timeout             = 6
        matcher             = "200-399"
      }
    }
  }

  tags = local.tags
}

# ── EC2 Auto Scaling Group ────────────────────────────────────────────────────
# Source: terraform-aws-modules/autoscaling/aws v9.2.1 (examples/complete/main.tf)
data "aws_ssm_parameter" "al2023" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64"
}

# checkov:skip=CKV_TF_1: Module source is pinned by version; commit hash pinning is out of scope for CRI.
module "app_asg" {
  source  = "terraform-aws-modules/autoscaling/aws"
  version = "9.2.1"

  name = "${local.name}-asg"

  min_size         = 2
  max_size         = 4
  desired_capacity = 2

  health_check_type   = "ELB"
  vpc_zone_identifier = local.effective_private_subnets

  traffic_source_attachments = {
    app_alb = {
      traffic_source_identifier = module.alb.target_groups["app_asg"].arn
      traffic_source_type       = "elbv2"
    }
  }

  launch_template_name        = "${local.name}-lt"
  launch_template_description = "App tier launch template"
  update_default_version      = true

  image_id          = data.aws_ssm_parameter.al2023.value
  instance_type     = "t3.micro"
  ebs_optimized     = true
  enable_monitoring = true

  create_iam_instance_profile = true
  iam_role_name               = "${local.name}-ec2"
  iam_role_description        = "App tier instance role — SSM access only"
  iam_role_policies = {
    AmazonSSMManagedInstanceCore = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
  }

  security_groups = [module.app_sg.security_group_id]

  metadata_options = {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  block_device_mappings = [
    {
      device_name = "/dev/xvda"
      ebs = {
        delete_on_termination = true
        encrypted             = true
        kms_key_id            = aws_kms_key.data.arn
        volume_size           = 20
        volume_type           = "gp3"
      }
    }
  ]

  tags = local.tags
}

# ── RDS PostgreSQL ────────────────────────────────────────────────────────────
# Source: terraform-aws-modules/rds/aws v7.2.0 (examples/complete-postgres/main.tf)
# checkov:skip=CKV_TF_1: Module source is pinned by version; commit hash pinning is out of scope for CRI.
module "db" {
  source  = "terraform-aws-modules/rds/aws"
  version = "7.2.0"

  identifier = "${local.name}-db"

  engine                   = "postgres"
  engine_version           = "17"
  engine_lifecycle_support = "open-source-rds-extended-support-disabled"
  family                   = "postgres17"
  major_engine_version     = "17"
  instance_class           = "db.t4g.large"

  allocated_storage     = 20
  max_allocated_storage = 100

  db_name  = "cridb"
  username = "cri_admin"
  port     = 5432

  manage_master_user_password                        = true
  manage_master_user_password_rotation               = true
  master_user_password_rotation_schedule_expression  = "rate(30 days)"
  iam_database_authentication_enabled                = true
  kms_key_id                                         = aws_kms_key.data.arn

  multi_az               = true
  db_subnet_group_name   = local.effective_database_subnet_group
  vpc_security_group_ids = [module.db_sg.security_group_id]

  maintenance_window                = "Mon:00:00-Mon:03:00"
  backup_window                     = "03:00-06:00"
  backup_retention_period           = 7
  skip_final_snapshot               = false
  final_snapshot_identifier_prefix  = "${local.name}-final"
  deletion_protection               = true

  enabled_cloudwatch_logs_exports = ["postgresql", "upgrade"]
  create_cloudwatch_log_group     = true

  performance_insights_enabled          = true
  performance_insights_retention_period = 7

  tags = local.tags
}

# ── IAM: Account-level hardening ──────────────────────────────────────────────

resource "aws_iam_account_password_policy" "strict" {
  minimum_password_length        = 14
  require_lowercase_characters   = true
  require_uppercase_characters   = true
  require_numbers                = true
  require_symbols                = true
  allow_users_to_change_password = true
  max_password_age               = 90
  password_reuse_prevention      = 24
  hard_expiry                    = false
}

data "aws_iam_policy_document" "require_mfa" {
  statement {
    sid    = "DenyAllExceptListedIfNoMFA"
    effect = "Deny"

    not_actions = [
      "iam:CreateVirtualMFADevice",
      "iam:EnableMFADevice",
      "iam:ResyncMFADevice",
      "iam:DeactivateMFADevice",
      "iam:ListMFADevices",
      "iam:ListVirtualMFADevices",
      "iam:GetAccountPasswordPolicy",
      "iam:GetUser",
      "iam:ChangePassword",
      "sts:GetSessionToken"
    ]

    resources = ["*"]

    condition {
      test     = "BoolIfExists"
      variable = "aws:MultiFactorAuthPresent"
      values   = ["false"]
    }
  }
}

resource "aws_iam_policy" "require_mfa" {
  name   = "${local.name}-require-mfa"
  policy = data.aws_iam_policy_document.require_mfa.json
}

# ── IAM: Groups ───────────────────────────────────────────────────────────────

resource "aws_iam_group" "devops" { name = "devops" }
resource "aws_iam_group" "backend" { name = "backend" }
resource "aws_iam_group" "analyst" { name = "analyst" }
resource "aws_iam_group" "auditor" { name = "auditor" }

# ── IAM: MFA attachment (all groups) ─────────────────────────────────────────
# Note: No aws_iam_user resources are defined here. In production these groups
# are populated via SSO federation (CKV_AWS_273). The groups and policies below
# demonstrate the least-privilege access patterns for each persona.

resource "aws_iam_group_policy_attachment" "devops_mfa" {
  group      = aws_iam_group.devops.name
  policy_arn = aws_iam_policy.require_mfa.arn
}

resource "aws_iam_group_policy_attachment" "backend_mfa" {
  group      = aws_iam_group.backend.name
  policy_arn = aws_iam_policy.require_mfa.arn
}

resource "aws_iam_group_policy_attachment" "analyst_mfa" {
  group      = aws_iam_group.analyst.name
  policy_arn = aws_iam_policy.require_mfa.arn
}

resource "aws_iam_group_policy_attachment" "auditor_mfa" {
  group      = aws_iam_group.auditor.name
  policy_arn = aws_iam_policy.require_mfa.arn
}

# ── IAM: Persona policies (scoped to this scenario's resources) ───────────────

data "aws_iam_policy_document" "devops_policy" {
  statement {
    effect = "Allow"
    actions = [
      "ec2:DescribeInstances",
      "autoscaling:DescribeAutoScalingGroups",
      "elasticloadbalancing:DescribeLoadBalancers"
    ]
    resources = ["*"]
  }

  statement {
    effect = "Allow"
    actions = [
      "rds:DescribeDBInstances",
      "rds:ListTagsForResource"
    ]
    resources = [module.db.db_instance_arn]
  }

  statement {
    effect = "Allow"
    actions = [
      "kms:Decrypt",
      "kms:Encrypt",
      "kms:GenerateDataKey*"
    ]
    resources = [aws_kms_key.data.arn]
  }
}

resource "aws_iam_policy" "devops_policy" {
  name   = "${local.name}-devops"
  policy = data.aws_iam_policy_document.devops_policy.json
}

resource "aws_iam_group_policy_attachment" "devops_policy" {
  group      = aws_iam_group.devops.name
  policy_arn = aws_iam_policy.devops_policy.arn
}

data "aws_iam_policy_document" "auditor_policy" {
  statement {
    effect = "Allow"
    actions = [
      "rds:DescribeDBInstances",
      "rds:ListTagsForResource"
    ]
    resources = [module.db.db_instance_arn]
  }

  statement {
    effect = "Allow"
    actions = [
      "elasticloadbalancing:DescribeLoadBalancers",
      "elasticloadbalancing:DescribeListeners",
      "elasticloadbalancing:DescribeTargetGroups"
    ]
    resources = ["*"]
  }

  statement {
    effect = "Allow"
    actions = [
      "s3:GetObject",
      "s3:ListBucket"
    ]
    resources = [
      module.log_bucket.s3_bucket_arn,
      "${module.log_bucket.s3_bucket_arn}/*"
    ]
  }

  statement {
    effect = "Allow"
    actions = [
      "kms:Decrypt",
      "kms:GenerateDataKey*"
    ]
    resources = [aws_kms_key.s3.arn]
  }
}

resource "aws_iam_policy" "auditor_policy" {
  name   = "${local.name}-auditor"
  policy = data.aws_iam_policy_document.auditor_policy.json
}

resource "aws_iam_group_policy_attachment" "auditor_policy" {
  group      = aws_iam_group.auditor.name
  policy_arn = aws_iam_policy.auditor_policy.arn
}
