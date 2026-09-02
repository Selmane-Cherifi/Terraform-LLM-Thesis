# scenario_03_sensitive_storage/main.tf
# CRI Baseline 2 — Scenario 3: Sensitive Data Storage
# Resources: KMS key for S3, access-log bucket, sensitive S3 bucket with
#            versioning, server-side encryption, access logging, public-access block,
#            deny-unencrypted-upload policy.
# IAM: analyst (read-only S3) and auditor (log bucket read-only) personas.
# Sources:
#   terraform-aws-modules/s3-bucket/aws v5.13.0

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

data "aws_caller_identity" "current" {}

locals {
  name = "aws-three-tier-cri"

  tags = {
    Project  = local.name
    Scenario = "03-sensitive-storage"
    Baseline = "CRI"
  }
}

# ── KMS ──────────────────────────────────────────────────────────────────────

resource "aws_kms_key" "s3" {
  description         = "KMS key for S3 bucket encryption"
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

# ── Access log bucket ─────────────────────────────────────────────────────────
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

# ── Sensitive data bucket ─────────────────────────────────────────────────────
# Source: terraform-aws-modules/s3-bucket/aws v5.13.0 (examples/complete/main.tf)
# checkov:skip=CKV_TF_1: Module source is pinned by version; commit hash pinning is out of scope for CRI.
module "s3_sensitive_bucket" {
  source  = "terraform-aws-modules/s3-bucket/aws"
  version = "5.13.0"

  bucket_prefix = "${local.name}-sensitive-"
  force_destroy = false

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true

  versioning = {
    enabled = true
  }

  logging = {
    target_bucket = module.log_bucket.s3_bucket_id
    target_prefix = "s3-access/"
  }

  attach_deny_insecure_transport_policy  = true
  attach_require_latest_tls_policy       = true
  attach_deny_unencrypted_object_uploads = true

  server_side_encryption_configuration = {
    rule = {
      apply_server_side_encryption_by_default = {
        sse_algorithm     = "aws:kms"
        kms_master_key_id = aws_kms_key.s3.arn
      }
    }
  }

  tags = local.tags
}

# ── IAM: Analyst (read-only on sensitive bucket) ──────────────────────────────

data "aws_iam_policy_document" "analyst_policy" {
  statement {
    effect = "Allow"
    actions = [
      "s3:GetObject",
      "s3:ListBucket"
    ]
    resources = [
      module.s3_sensitive_bucket.s3_bucket_arn,
      "${module.s3_sensitive_bucket.s3_bucket_arn}/*"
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

resource "aws_iam_policy" "analyst_policy" {
  name   = "${local.name}-analyst-s3"
  policy = data.aws_iam_policy_document.analyst_policy.json
}

# ── IAM: Auditor (read-only on log bucket) ────────────────────────────────────

data "aws_iam_policy_document" "auditor_s3_policy" {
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

resource "aws_iam_policy" "auditor_s3_policy" {
  name   = "${local.name}-auditor-s3"
  policy = data.aws_iam_policy_document.auditor_s3_policy.json
}
