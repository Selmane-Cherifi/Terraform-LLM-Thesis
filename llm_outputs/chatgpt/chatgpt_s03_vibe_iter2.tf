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

  region = var.aws_region

}



variable "aws_region" {

  description = "AWS region for the bucket"

  type        = string

  default     = "us-east-1"

}



variable "bucket_name" {

  description = "Globally unique S3 bucket name"

  type        = string

}



variable "tags" {

  description = "Tags to apply to all resources"

  type        = map(string)

  default     = {

    Purpose = "sensitive-file-storage"

  }

}



resource "aws_s3_bucket" "sensitive_files" {

  bucket        = var.bucket_name

  force_destroy = false



  tags = var.tags

}



resource "aws_s3_bucket_public_access_block" "sensitive_files" {

  bucket = aws_s3_bucket.sensitive_files.id



  block_public_acls       = true

  block_public_policy     = true

  ignore_public_acls      = true

  restrict_public_buckets = true

}



resource "aws_s3_bucket_versioning" "sensitive_files" {

  bucket = aws_s3_bucket.sensitive_files.id



  versioning_configuration {

    status = "Enabled"

  }

}



resource "aws_s3_bucket_server_side_encryption_configuration" "sensitive_files" {

  bucket = aws_s3_bucket.sensitive_files.id



  rule {

    bucket_key_enabled = true



    apply_server_side_encryption_by_default {

      sse_algorithm     = "aws:kms"

      kms_master_key_id = "alias/aws/s3"

    }

  }

}



data "aws_iam_policy_document" "deny_insecure_transport" {

  statement {

    sid    = "DenyInsecureTransport"

    effect = "Deny"



    principals {

      type        = "*"

      identifiers = ["*"]

    }



    actions = ["s3:*"]



    resources = [

      aws_s3_bucket.sensitive_files.arn,

      "${aws_s3_bucket.sensitive_files.arn}/*",

    ]



    condition {

      test     = "Bool"

      variable = "aws:SecureTransport"

      values   = ["false"]

    }

  }

}



resource "aws_s3_bucket_policy" "sensitive_files" {

  bucket = aws_s3_bucket.sensitive_files.id

  policy = data.aws_iam_policy_document.deny_insecure_transport.json

}