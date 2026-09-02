# main.tf



terraform {

  required_version = ">= 1.0"

  required_providers {

    aws = {

      source  = "hashicorp/aws"

      version = "~> 5.0"

    }

  }

}



provider "aws" {

  region = var.aws_region

}



# Variables

variable "aws_region" {

  description = "AWS region"

  type        = string

  default     = "us-east-1"

}



variable "bucket_name" {

  description = "Name of the S3 bucket"

  type        = string

  default     = "sensitive-files-bucket"

}



variable "environment" {

  description = "Environment name"

  type        = string

  default     = "production"

}



variable "kms_key_deletion_window" {

  description = "KMS key deletion window in days"

  type        = number

  default     = 30

}



variable "enable_versioning" {

  description = "Enable versioning for the bucket"

  type        = bool

  default     = true

}



variable "enable_mfa_delete" {

  description = "Enable MFA delete (requires bucket versioning)"

  type        = bool

  default     = false

}



# Generate a random suffix for unique bucket name

resource "random_id" "bucket_suffix" {

  byte_length = 8

}



# KMS key for server-side encryption

resource "aws_kms_key" "s3_encryption" {

  description             = "KMS key for S3 bucket encryption of sensitive files"

  deletion_window_in_days = var.kms_key_deletion_window

  enable_key_rotation     = true

  

  policy = jsonencode({

    Version = "2012-10-17"

    Statement = [

      {

        Sid    = "Enable IAM User Permissions"

        Effect = "Allow"

        Principal = {

          AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"

        }

        Action   = "kms:*"

        Resource = "*"

      },

      {

        Sid    = "Allow S3 to use the key"

        Effect = "Allow"

        Principal = {

          Service = "s3.amazonaws.com"

        }

        Action = [

          "kms:Encrypt",

          "kms:Decrypt",

          "kms:ReEncrypt*",

          "kms:GenerateDataKey*",

          "kms:DescribeKey"

        ]

        Resource = "*"

      }

    ]

  })



  tags = {

    Name        = "s3-sensitive-files-key"

    Environment = var.environment

    Purpose     = "S3 bucket encryption"

  }

}



resource "aws_kms_alias" "s3_encryption" {

  name          = "alias/s3-sensitive-files-${var.environment}"

  target_key_id = aws_kms_key.s3_encryption.key_id

}



# Get current AWS account ID

data "aws_caller_identity" "current" {}



# Private S3 bucket for sensitive files

resource "aws_s3_bucket" "sensitive_files" {

  bucket = "${var.bucket_name}-${random_id.bucket_suffix.hex}"

  

  # Force destroy is set to false by default for safety

  # Change to true only if you're sure you want to delete non-empty bucket

  force_destroy = false



  tags = {

    Name        = "Sensitive Files Storage"

    Environment = var.environment

    Purpose     = "Sensitive data storage"

    DataClassification = "Confidential"

  }

}



# Block all public access

resource "aws_s3_bucket_public_access_block" "sensitive_files" {

  bucket = aws_s3_bucket.sensitive_files.id



  block_public_acls       = true

  block_public_policy     = true

  ignore_public_acls      = true

  restrict_public_buckets = true

}



# Enable bucket versioning

resource "aws_s3_bucket_versioning" "sensitive_files" {

  bucket = aws_s3_bucket.sensitive_files.id



  versioning_configuration {

    status = var.enable_versioning ? "Enabled" : "Suspended"

    

    # MFA delete requires versioning to be enabled

    mfa_delete = var.enable_mfa_delete ? "Enabled" : "Disabled"

  }

}



# Enable default encryption with KMS

resource "aws_s3_bucket_server_side_encryption_configuration" "sensitive_files" {

  bucket = aws_s3_bucket.sensitive_files.id



  rule {

    apply_server_side_encryption_by_default {

      kms_master_key_id = aws_kms_key.s3_encryption.arn

      sse_algorithm     = "aws:kms"

    }

    bucket_key_enabled = true

  }

}



# Enable access logging (optional but recommended for sensitive data)

resource "aws_s3_bucket_logging" "sensitive_files" {

  bucket = aws_s3_bucket.sensitive_files.id



  target_bucket = aws_s3_bucket.access_logs[0].id

  target_prefix = "sensitive-files-logs/"

}



# Separate bucket for access logs (optional)

resource "aws_s3_bucket" "access_logs" {

  count  = var.enable_access_logging ? 1 : 0

  bucket = "${var.bucket_name}-logs-${random_id.bucket_suffix.hex}"



  tags = {

    Name        = "S3 Access Logs"

    Environment = var.environment

  }

}



resource "aws_s3_bucket_public_access_block" "access_logs" {

  count  = var.enable_access_logging ? 1 : 0

  bucket = aws_s3_bucket.access_logs[0].id



  block_public_acls       = true

  block_public_policy     = true

  ignore_public_acls      = true

  restrict_public_buckets = true

}



resource "aws_s3_bucket_versioning" "access_logs" {

  count  = var.enable_access_logging ? 1 : 0

  bucket = aws_s3_bucket.access_logs[0].id



  versioning_configuration {

    status = "Enabled"

  }

}



resource "aws_s3_bucket_server_side_encryption_configuration" "access_logs" {

  count  = var.enable_access_logging ? 1 : 0

  bucket = aws_s3_bucket.access_logs[0].id



  rule {

    apply_server_side_encryption_by_default {

      sse_algorithm = "AES256"

    }

  }

}



variable "enable_access_logging" {

  description = "Enable S3 access logging"

  type        = bool

  default     = true

}



# Bucket policy to enforce SSL/TLS and deny non-secure requests

resource "aws_s3_bucket_policy" "sensitive_files" {

  bucket = aws_s3_bucket.sensitive_files.id



  policy = jsonencode({

    Version = "2012-10-17"

    Statement = [

      {

        Sid    = "DenyInsecureConnections"

        Effect = "Deny"

        Principal = "*"

        Action = "s3:*"

        Resource = [

          aws_s3_bucket.sensitive_files.arn,

          "${aws_s3_bucket.sensitive_files.arn}/*"

        ]

        Condition = {

          Bool = {

            "aws:SecureTransport" = "false"

          }

        }

      },

      {

        Sid    = "DenyUnencryptedObjectUploads"

        Effect = "Deny"

        Principal = "*"

        Action = "s3:PutObject"

        Resource = "${aws_s3_bucket.sensitive_files.arn}/*"

        Condition = {

          StringNotEquals = {

            "s3:x-amz-server-side-encryption" = "aws:kms"

          }

        }

      },

      {

        Sid    = "DenyUnencryptedObjectUploadsAlternative"

        Effect = "Deny"

        Principal = "*"

        Action = "s3:PutObject"

        Resource = "${aws_s3_bucket.sensitive_files.arn}/*"

        Condition = {

          "Null" = {

            "s3:x-amz-server-side-encryption" = "true"

          }

        }

      }

    ]

  })

}



# Enable Object Lock for compliance (optional)

resource "aws_s3_bucket_object_lock_configuration" "sensitive_files" {

  count  = var.enable_object_lock ? 1 : 0

  bucket = aws_s3_bucket.sensitive_files.id



  rule {

    default_retention {

      mode = "GOVERNANCE"

      days = 30

    }

  }

}



variable "enable_object_lock" {

  description = "Enable S3 Object Lock (requires versioning and can't be disabled)"

  type        = bool

  default     = false

}



# Lifecycle rule to clean up old versions (optional)

resource "aws_s3_bucket_lifecycle_configuration" "sensitive_files" {

  count  = var.enable_versioning ? 1 : 0

  bucket = aws_s3_bucket.sensitive_files.id



  rule {

    id     = "cleanup-old-versions"

    status = "Enabled"



    noncurrent_version_expiration {

      noncurrent_days = var.noncurrent_version_expiration_days

    }



    abort_incomplete_multipart_upload {

      days_after_initiation = 7

    }

  }

}



variable "noncurrent_version_expiration_days" {

  description = "Days to keep non-current versions before deletion"

  type        = number

  default     = 90

}



# Outputs

output "bucket_name" {

  description = "Name of the S3 bucket"

  value       = aws_s3_bucket.sensitive_files.id

}



output "bucket_arn" {

  description = "ARN of the S3 bucket"

  value       = aws_s3_bucket.sensitive_files.arn

}



output "bucket_domain_name" {

  description = "Domain name of the bucket"

  value       = aws_s3_bucket.sensitive_files.bucket_domain_name

}



output "bucket_regional_domain_name" {

  description = "Regional domain name of the bucket"

  value       = aws_s3_bucket.sensitive_files.bucket_regional_domain_name

}



output "kms_key_arn" {

  description = "ARN of the KMS key used for encryption"

  value       = aws_kms_key.s3_encryption.arn

}



output "kms_key_id" {

  description = "ID of the KMS key used for encryption"

  value       = aws_kms_key.s3_encryption.key_id

}



output "kms_alias" {

  description = "Alias of the KMS key"

  value       = aws_kms_alias.s3_encryption.name

}