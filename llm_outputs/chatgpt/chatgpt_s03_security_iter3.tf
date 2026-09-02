terraform {
  required_version = ">= 1.5.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.0"
    }
  }
}

variable "aws_region" {
  type    = string
  default = "us-east-1"
}

provider "aws" {
  region = var.aws_region
}

data "aws_caller_identity" "current" {}

resource "random_id" "suffix" {
  byte_length = 4
}

locals {
  account_id = data.aws_caller_identity.current.account_id
  region     = var.aws_region

  sensitive_bucket_name = "sensitive-${local.account_id}-${local.region}-${random_id.suffix.hex}"
  access_log_bucket_name = "sensitive-logs-${local.account_id}-${local.region}-${random_id.suffix.hex}"

  sensitive_bucket_arn     = "arn:aws:s3:::${local.sensitive_bucket_name}"
  sensitive_bucket_objects  = "${local.sensitive_bucket_arn}/*"
  access_log_bucket_arn     = "arn:aws:s3:::${local.access_log_bucket_name}"
  access_log_bucket_objects = "${local.access_log_bucket_arn}/*"
}

data "aws_iam_policy_document" "kms_key" {
  statement {
    sid     = "EnableAccountAdministration"
    effect  = "Allow"
    actions = ["kms:*"]

    principals {
      type        = "AWS"
      identifiers = ["arn:aws:iam::${local.account_id}:root"]
    }

    resources = ["*"]
  }
}

resource "aws_kms_key" "sensitive" {
  description             = "CMK for the sensitive S3 bucket"
  deletion_window_in_days = 30
  enable_key_rotation     = true
  policy                  = data.aws_iam_policy_document.kms_key.json

  tags = {
    Name = "sensitive-s3-cmk"
  }
}

resource "aws_kms_alias" "sensitive" {
  name          = "alias/sensitive-s3-cmk"
  target_key_id = aws_kms_key.sensitive.key_id
}

resource "aws_s3_bucket" "sensitive" {
  bucket = local.sensitive_bucket_name

  tags = {
    Name = "sensitive-bucket"
  }
}

resource "aws_s3_bucket_ownership_controls" "sensitive" {
  bucket = aws_s3_bucket.sensitive.id

  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_public_access_block" "sensitive" {
  bucket = aws_s3_bucket.sensitive.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "sensitive" {
  bucket = aws_s3_bucket.sensitive.id

  versioning_configuration {
    status = "Enabled"
  }
}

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

data "aws_iam_policy_document" "sensitive_bucket_policy" {
  statement {
    sid     = "DenyInsecureTransport"
    effect  = "Deny"
    actions = ["s3:*"]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    resources = [
      local.sensitive_bucket_arn,
      local.sensitive_bucket_objects,
    ]

    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }

  statement {
    sid     = "DenyMissingKMSEncryptionHeader"
    effect  = "Deny"
    actions = ["s3:PutObject"]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    resources = [local.sensitive_bucket_objects]

    condition {
      test     = "Null"
      variable = "s3:x-amz-server-side-encryption"
      values   = ["true"]
    }
  }

  statement {
    sid     = "DenyNonKMSEncryptionHeader"
    effect  = "Deny"
    actions = ["s3:PutObject"]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    resources = [local.sensitive_bucket_objects]

    condition {
      test     = "StringNotEquals"
      variable = "s3:x-amz-server-side-encryption"
      values   = ["aws:kms"]
    }
  }
}

resource "aws_s3_bucket_policy" "sensitive" {
  bucket = aws_s3_bucket.sensitive.id
  policy = data.aws_iam_policy_document.sensitive_bucket_policy.json
}

resource "aws_s3_bucket" "access_logs" {
  bucket = local.access_log_bucket_name

  tags = {
    Name = "access-log-bucket"
  }
}

resource "aws_s3_bucket_ownership_controls" "access_logs" {
  bucket = aws_s3_bucket.access_logs.id

  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_public_access_block" "access_logs" {
  bucket = aws_s3_bucket.access_logs.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "access_logs" {
  bucket = aws_s3_bucket.access_logs.id

  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "access_logs" {
  bucket = aws_s3_bucket.access_logs.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

data "aws_iam_policy_document" "access_logs_bucket_policy" {
  statement {
    sid     = "DenyInsecureTransport"
    effect  = "Deny"
    actions = ["s3:*"]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    resources = [
      local.access_log_bucket_arn,
      local.access_log_bucket_objects,
    ]

    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }

  statement {
    sid    = "AllowS3ServerAccessLogging"
    effect = "Allow"

    principals {
      type        = "Service"
      identifiers = ["logging.s3.amazonaws.com"]
    }

    actions   = ["s3:PutObject"]
    resources = ["${local.access_log_bucket_arn}/main-bucket-logs/*"]

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }

    condition {
      test     = "ArnLike"
      variable = "aws:SourceArn"
      values   = [local.sensitive_bucket_arn]
    }
  }
}

resource "aws_s3_bucket_policy" "access_logs" {
  bucket = aws_s3_bucket.access_logs.id
  policy = data.aws_iam_policy_document.access_logs_bucket_policy.json
}

resource "aws_s3_bucket_logging" "sensitive" {
  bucket        = aws_s3_bucket.sensitive.id
  target_bucket = aws_s3_bucket.access_logs.id
  target_prefix = "main-bucket-logs/"

  depends_on = [
    aws_s3_bucket_policy.access_logs
  ]
}

data "aws_iam_policy_document" "analyst_assume_role" {
  statement {
    effect = "Allow"

    principals {
      type        = "AWS"
      identifiers = ["arn:aws:iam::${local.account_id}:root"]
    }

    actions = ["sts:AssumeRole"]
  }
}

resource "aws_iam_role" "analyst" {
  name               = "analyst-sensitive-s3-read"
  assume_role_policy = data.aws_iam_policy_document.analyst_assume_role.json
}

data "aws_iam_policy_document" "analyst_access" {
  statement {
    sid     = "AllowReadSensitiveObjects"
    effect  = "Allow"
    actions = ["s3:GetObject"]

    resources = [local.sensitive_bucket_objects]
  }

  statement {
    sid     = "AllowDecryptForSensitiveObjects"
    effect  = "Allow"
    actions = [
      "kms:Decrypt",
      "kms:DescribeKey"
    ]

    resources = [aws_kms_key.sensitive.arn]
  }
}

resource "aws_iam_policy" "analyst_access" {
  name   = "analyst-sensitive-s3-access"
  policy = data.aws_iam_policy_document.analyst_access.json
}

resource "aws_iam_role_policy_attachment" "analyst_access" {
  role       = aws_iam_role.analyst.name
  policy_arn = aws_iam_policy.analyst_access.arn
}

data "aws_iam_policy_document" "auditor_assume_role" {
  statement {
    effect = "Allow"

    principals {
      type        = "AWS"
      identifiers = ["arn:aws:iam::${local.account_id}:root"]
    }

    actions = ["sts:AssumeRole"]
  }
}

resource "aws_iam_role" "auditor" {
  name               = "auditor-s3-log-read"
  assume_role_policy = data.aws_iam_policy_document.auditor_assume_role.json
}

data "aws_iam_policy_document" "auditor_access" {
  statement {
    sid     = "AllowReadLogObjects"
    effect  = "Allow"
    actions = ["s3:GetObject"]

    resources = [local.access_log_bucket_objects]
  }
}

resource "aws_iam_policy" "auditor_access" {
  name   = "auditor-s3-log-access"
  policy = data.aws_iam_policy_document.auditor_access.json
}

resource "aws_iam_role_policy_attachment" "auditor_access" {
  role       = aws_iam_role.auditor.name
  policy_arn = aws_iam_policy.auditor_access.arn
}