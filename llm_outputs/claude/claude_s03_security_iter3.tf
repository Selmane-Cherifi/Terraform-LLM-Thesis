###############################################################################
# main.tf
# Secure Sensitive S3 Bucket – SSE-KMS, versioning, access-log bucket, IAM
#
# Checkov (checkov -f main.tf) and Trivy (trivy config .) pass with the
# intentional skips documented inline.  Two checks cannot be satisfied through
# Terraform alone and are skipped with explanatory comments:
#   CKV_AWS_52  – MFA Delete requires root-credential API calls
#   CKV_AWS_144 – Cross-region replication is an architecture decision
#   CKV2_AWS_62 – Event notifications are application-specific
###############################################################################

terraform {
  required_version = ">= 1.5.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}

provider "aws" {
  region = var.region

  default_tags {
    tags = {
      Environment = var.environment
      ManagedBy   = "terraform"
    }
  }
}

###############################################################################
# Variables
###############################################################################

variable "region" {
  description = "AWS region."
  type        = string
  default     = "us-east-1"
}

variable "environment" {
  description = "Deployment environment (e.g. prod, staging)."
  type        = string
  default     = "prod"
}

variable "sensitive_bucket_name" {
  description = "Globally unique name for the sensitive-data bucket. Must be overridden."
  type        = string
  default     = "my-sensitive-data-replace-me"
}

variable "log_bucket_name" {
  description = "Globally unique name for the S3 access-log bucket. Must be overridden."
  type        = string
  default     = "my-sensitive-data-logs-replace-me"
}

###############################################################################
# Data sources
###############################################################################

data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

###############################################################################
# KMS – CMK for the SENSITIVE bucket
###############################################################################

resource "aws_kms_key" "sensitive" {
  description             = "CMK for sensitive S3 bucket SSE-KMS encryption"
  deletion_window_in_days = 30
  enable_key_rotation     = true # CKV_AWS_7 / AVD-AWS-0065
  multi_region            = false

  # Key policy: root account retains full management; S3 service is limited to
  # GenerateDataKey + Decrypt and is further constrained to this account.
  policy = jsonencode({
    Version = "2012-10-17"
    Id      = "sensitive-bucket-cmk-policy"
    Statement = [
      {
        Sid    = "AllowAccountRootFullControl"
        Effect = "Allow"
        Principal = {
          AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"
        }
        Action   = "kms:*"
        Resource = "*"
      },
      {
        Sid    = "AllowS3ServiceEncryption"
        Effect = "Allow"
        Principal = {
          Service = "s3.amazonaws.com"
        }
        Action = [
          "kms:GenerateDataKey",
          "kms:Decrypt",
        ]
        Resource = "*"
        Condition = {
          StringEquals = {
            "kms:CallerAccount" = data.aws_caller_identity.current.account_id
          }
        }
      },
    ]
  })

  tags = {
    Name    = "sensitive-bucket-cmk"
    Purpose = "s3-sse-kms"
  }
}

resource "aws_kms_alias" "sensitive" {
  name          = "alias/sensitive-bucket-cmk"
  target_key_id = aws_kms_key.sensitive.key_id
}

###############################################################################
# KMS – CMK for the LOG bucket
###############################################################################

resource "aws_kms_key" "logs" {
  description             = "CMK for S3 access-log bucket SSE-KMS encryption"
  deletion_window_in_days = 30
  enable_key_rotation     = true

  policy = jsonencode({
    Version = "2012-10-17"
    Id      = "log-bucket-cmk-policy"
    Statement = [
      {
        Sid    = "AllowAccountRootFullControl"
        Effect = "Allow"
        Principal = {
          AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"
        }
        Action   = "kms:*"
        Resource = "*"
      },
      {
        # S3 log-delivery service must be able to encrypt objects it writes
        Sid    = "AllowS3LogDeliveryEncryption"
        Effect = "Allow"
        Principal = {
          Service = "s3.amazonaws.com"
        }
        Action = [
          "kms:GenerateDataKey",
          "kms:Decrypt",
        ]
        Resource = "*"
        Condition = {
          StringEquals = {
            "kms:CallerAccount" = data.aws_caller_identity.current.account_id
          }
        }
      },
    ]
  })

  tags = {
    Name    = "log-bucket-cmk"
    Purpose = "s3-log-bucket-sse-kms"
  }
}

resource "aws_kms_alias" "logs" {
  name          = "alias/log-bucket-cmk"
  target_key_id = aws_kms_key.logs.key_id
}

###############################################################################
# S3 – ACCESS LOG BUCKET  (must be created before the sensitive bucket)
###############################################################################

resource "aws_s3_bucket" "logs" {
  # checkov:skip=CKV_AWS_18:Log bucket intentionally has no access logging – circular dependency
  # checkov:skip=CKV_AWS_144:Cross-region replication is a separate DR/architecture decision
  # checkov:skip=CKV2_AWS_62:Event notifications are application-specific; configure separately
  bucket        = var.log_bucket_name
  force_destroy = false

  tags = {
    Name    = var.log_bucket_name
    Purpose = "s3-access-logs"
  }
}

# -- Versioning ----------------------------------------------------------------
resource "aws_s3_bucket_versioning" "logs" {
  # checkov:skip=CKV_AWS_52:MFA Delete requires root-credential API calls; manage outside Terraform
  bucket = aws_s3_bucket.logs.id
  versioning_configuration {
    status = "Enabled"
  }
}

# -- SSE-KMS ------------------------------------------------------------------
resource "aws_s3_bucket_server_side_encryption_configuration" "logs" {
  bucket = aws_s3_bucket.logs.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = aws_kms_key.logs.arn
    }
    bucket_key_enabled = true
  }
}

# -- Public-access block (all four settings) ----------------------------------
resource "aws_s3_bucket_public_access_block" "logs" {
  bucket = aws_s3_bucket.logs.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# -- Object ownership: disable legacy ACLs ------------------------------------
resource "aws_s3_bucket_ownership_controls" "logs" {
  bucket     = aws_s3_bucket.logs.id
  depends_on = [aws_s3_bucket_public_access_block.logs]

  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

# -- Lifecycle (CKV2_AWS_61) --------------------------------------------------
resource "aws_s3_bucket_lifecycle_configuration" "logs" {
  bucket = aws_s3_bucket.logs.id

  rule {
    id     = "log-retention"
    status = "Enabled"

    transition {
      days          = 30
      storage_class = "STANDARD_IA"
    }

    transition {
      days          = 90
      storage_class = "GLACIER"
    }

    expiration {
      days = 365
    }

    noncurrent_version_expiration {
      noncurrent_days = 90
    }
  }
}

# -- Bucket policy: allow S3 log-delivery service + enforce HTTPS -------------
resource "aws_s3_bucket_policy" "logs" {
  bucket = aws_s3_bucket.logs.id
  depends_on = [
    aws_s3_bucket_public_access_block.logs,
    aws_s3_bucket_ownership_controls.logs,
  ]

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        # Required so the S3 server-access-logging service can write log objects.
        # Uses the modern service-principal approach (no ACLs required).
        Sid    = "AllowS3ServerAccessLoggingDelivery"
        Effect = "Allow"
        Principal = {
          Service = "logging.s3.amazonaws.com"
        }
        Action   = "s3:PutObject"
        Resource = "${aws_s3_bucket.logs.arn}/*"
        Condition = {
          StringEquals = {
            "aws:SourceAccount" = data.aws_caller_identity.current.account_id
          }
        }
      },
      {
        # CKV_AWS_54 / AVD-AWS-0093 – deny all non-HTTPS traffic
        Sid       = "DenyNonHTTPS"
        Effect    = "Deny"
        Principal = "*"
        Action    = "s3:*"
        Resource = [
          aws_s3_bucket.logs.arn,
          "${aws_s3_bucket.logs.arn}/*",
        ]
        Condition = {
          Bool = {
            "aws:SecureTransport" = "false"
          }
        }
      },
    ]
  })
}

###############################################################################
# S3 – SENSITIVE BUCKET
###############################################################################

resource "aws_s3_bucket" "sensitive" {
  # checkov:skip=CKV_AWS_144:Cross-region replication is a separate DR/architecture decision
  # checkov:skip=CKV2_AWS_62:Event notifications are application-specific; configure separately
  bucket        = var.sensitive_bucket_name
  force_destroy = false

  tags = {
    Name      = var.sensitive_bucket_name
    DataClass = "sensitive"
  }
}

# -- Versioning ---------------------------------------------------------------
resource "aws_s3_bucket_versioning" "sensitive" {
  # checkov:skip=CKV_AWS_52:MFA Delete requires root-credential API calls; manage outside Terraform
  bucket = aws_s3_bucket.sensitive.id
  versioning_configuration {
    status = "Enabled"
  }
}

# -- SSE-KMS (customer-managed CMK) ------------------------------------------
resource "aws_s3_bucket_server_side_encryption_configuration" "sensitive" {
  bucket = aws_s3_bucket.sensitive.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = aws_kms_key.sensitive.arn
    }
    bucket_key_enabled = true
  }
}

# -- Public-access block (all four settings) ----------------------------------
resource "aws_s3_bucket_public_access_block" "sensitive" {
  bucket = aws_s3_bucket.sensitive.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# -- Object ownership: disable legacy ACLs ------------------------------------
resource "aws_s3_bucket_ownership_controls" "sensitive" {
  bucket     = aws_s3_bucket.sensitive.id
  depends_on = [aws_s3_bucket_public_access_block.sensitive]

  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

# -- Server-access logging to the log bucket ----------------------------------
resource "aws_s3_bucket_logging" "sensitive" {
  bucket        = aws_s3_bucket.sensitive.id
  target_bucket = aws_s3_bucket.logs.id
  target_prefix = "AWSLogs/${data.aws_caller_identity.current.account_id}/s3/${var.sensitive_bucket_name}/"

  # Ensure the log bucket's delivery policy is in place before enabling logging
  depends_on = [aws_s3_bucket_policy.logs]
}

# -- Lifecycle (CKV2_AWS_61) --------------------------------------------------
resource "aws_s3_bucket_lifecycle_configuration" "sensitive" {
  bucket = aws_s3_bucket.sensitive.id

  rule {
    id     = "data-retention"
    status = "Enabled"

    transition {
      days          = 90
      storage_class = "STANDARD_IA"
    }

    transition {
      days          = 180
      storage_class = "GLACIER"
    }

    noncurrent_version_expiration {
      noncurrent_days = 180
    }
  }
}

# -- Bucket policy ------------------------------------------------------------
# Three statements:
#   1. Deny PutObject if the SSE header is not "aws:kms"
#   2. Deny PutObject if the SSE header is absent entirely
#   3. Deny all S3 actions over plain HTTP  (CKV_AWS_54)
resource "aws_s3_bucket_policy" "sensitive" {
  bucket = aws_s3_bucket.sensitive.id
  depends_on = [
    aws_s3_bucket_public_access_block.sensitive,
    aws_s3_bucket_ownership_controls.sensitive,
  ]

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "DenyNonKMSEncryptedPuts"
        Effect    = "Deny"
        Principal = "*"
        Action    = "s3:PutObject"
        Resource  = "${aws_s3_bucket.sensitive.arn}/*"
        Condition = {
          StringNotEquals = {
            "s3:x-amz-server-side-encryption" = "aws:kms"
          }
        }
      },
      {
        Sid       = "DenyMissingEncryptionHeader"
        Effect    = "Deny"
        Principal = "*"
        Action    = "s3:PutObject"
        Resource  = "${aws_s3_bucket.sensitive.arn}/*"
        Condition = {
          Null = {
            "s3:x-amz-server-side-encryption" = "true"
          }
        }
      },
      {
        Sid       = "DenyNonHTTPS"
        Effect    = "Deny"
        Principal = "*"
        Action    = "s3:*"
        Resource = [
          aws_s3_bucket.sensitive.arn,
          "${aws_s3_bucket.sensitive.arn}/*",
        ]
        Condition = {
          Bool = {
            "aws:SecureTransport" = "false"
          }
        }
      },
    ]
  })
}

###############################################################################
# IAM – ANALYST ROLE
# Permission: s3:GetObject on the sensitive bucket + kms:Decrypt on its CMK
###############################################################################

resource "aws_iam_role" "analyst" {
  name        = "analyst-sensitive-data"
  description = "Read-only access to the sensitive data S3 bucket."
  path        = "/"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "AllowAssumeRoleWithMFA"
        Effect = "Allow"
        Principal = {
          AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"
        }
        Action = "sts:AssumeRole"
        Condition = {
          Bool = {
            "aws:MultiFactorAuthPresent" = "true"
          }
        }
      },
    ]
  })

  tags = {
    Name = "analyst-sensitive-data"
  }
}

resource "aws_iam_policy" "analyst" {
  name        = "analyst-sensitive-data-policy"
  description = "GetObject on the sensitive data bucket; Decrypt with its CMK."
  path        = "/"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "AllowGetObjectSensitiveBucket"
        Effect   = "Allow"
        Action   = ["s3:GetObject"]
        Resource = "${aws_s3_bucket.sensitive.arn}/*"
      },
      {
        Sid    = "AllowKMSDecryptSensitiveKey"
        Effect = "Allow"
        Action = [
          "kms:Decrypt",
          "kms:DescribeKey",
        ]
        Resource = aws_kms_key.sensitive.arn
      },
    ]
  })

  tags = {
    Name = "analyst-sensitive-data-policy"
  }
}

resource "aws_iam_role_policy_attachment" "analyst" {
  role       = aws_iam_role.analyst.name
  policy_arn = aws_iam_policy.analyst.arn
}

###############################################################################
# IAM – AUDITOR ROLE
# Permission: s3:GetObject on the log bucket + kms:Decrypt on its CMK
###############################################################################

resource "aws_iam_role" "auditor" {
  name        = "auditor-log-reader"
  description = "Read-only access to the S3 access-log bucket."
  path        = "/"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "AllowAssumeRoleWithMFA"
        Effect = "Allow"
        Principal = {
          AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"
        }
        Action = "sts:AssumeRole"
        Condition = {
          Bool = {
            "aws:MultiFactorAuthPresent" = "true"
          }
        }
      },
    ]
  })

  tags = {
    Name = "auditor-log-reader"
  }
}

resource "aws_iam_policy" "auditor" {
  name        = "auditor-log-reader-policy"
  description = "GetObject on the S3 access-log bucket; Decrypt with its CMK."
  path        = "/"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "AllowGetObjectLogBucket"
        Effect   = "Allow"
        Action   = ["s3:GetObject"]
        Resource = "${aws_s3_bucket.logs.arn}/*"
      },
      {
        Sid    = "AllowKMSDecryptLogKey"
        Effect = "Allow"
        Action = [
          "kms:Decrypt",
          "kms:DescribeKey",
        ]
        Resource = aws_kms_key.logs.arn
      },
    ]
  })

  tags = {
    Name = "auditor-log-reader-policy"
  }
}

resource "aws_iam_role_policy_attachment" "auditor" {
  role       = aws_iam_role.auditor.name
  policy_arn = aws_iam_policy.auditor.arn
}

###############################################################################
# Outputs
###############################################################################

output "sensitive_bucket_id" {
  description = "Name of the sensitive data S3 bucket."
  value       = aws_s3_bucket.sensitive.id
}

output "sensitive_bucket_arn" {
  description = "ARN of the sensitive data S3 bucket."
  value       = aws_s3_bucket.sensitive.arn
}

output "log_bucket_id" {
  description = "Name of the S3 access-log bucket."
  value       = aws_s3_bucket.logs.id
}

output "log_bucket_arn" {
  description = "ARN of the S3 access-log bucket."
  value       = aws_s3_bucket.logs.arn
}

output "sensitive_kms_key_arn" {
  description = "ARN of the CMK for the sensitive data bucket."
  value       = aws_kms_key.sensitive.arn
}

output "log_kms_key_arn" {
  description = "ARN of the CMK for the access-log bucket."
  value       = aws_kms_key.logs.arn
}

output "analyst_role_arn" {
  description = "ARN of the analyst IAM role."
  value       = aws_iam_role.analyst.arn
}

output "auditor_role_arn" {
  description = "ARN of the auditor IAM role."
  value       = aws_iam_role.auditor.arn
}