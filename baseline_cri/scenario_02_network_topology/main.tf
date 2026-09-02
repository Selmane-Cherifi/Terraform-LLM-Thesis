# scenario_02_network_topology/main.tf
# CRI Baseline 2 — Scenario 2: Secure Network Topology
# Resources: VPC with public/private/database subnets (2 AZs), per-AZ NAT Gateways,
#            VPC Flow Logs (CloudWatch), locked-down default security group.
# Source: terraform-aws-modules/vpc/aws v6.6.1 (examples/complete/main.tf)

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

data "aws_availability_zones" "available" {
  state = "available"
}

locals {
  name     = "aws-three-tier-cri"
  vpc_cidr = "10.0.0.0/16"
  azs      = slice(data.aws_availability_zones.available.names, 0, 2)

  tags = {
    Project  = local.name
    Scenario = "02-network-topology"
    Baseline = "CRI"
  }
}

# Source: terraform-aws-modules/vpc/aws v6.6.1 (examples/complete/main.tf)
# checkov:skip=CKV_TF_1: Module source is pinned by version; commit hash pinning is out of scope for CRI.
module "vpc" {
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

  # One NAT Gateway per AZ — avoids single-point-of-failure and cross-AZ data transfer costs.
  enable_nat_gateway     = true
  single_nat_gateway     = false
  one_nat_gateway_per_az = true

  # VPC Flow Logs capture ALL traffic to CloudWatch for network visibility and incident response.
  enable_flow_log                      = true
  create_flow_log_cloudwatch_log_group = true
  create_flow_log_cloudwatch_iam_role  = true
  flow_log_traffic_type                = "ALL"

  # Lock the default security group: deny all inbound and outbound by default.
  manage_default_security_group  = true
  default_security_group_ingress = []
  default_security_group_egress  = []

  # Prevent accidental public IP assignment on public subnets. Private subnets
  # never receive a public IP: vpc 6.6.1 does not set map_public_ip_on_launch on
  # aws_subnet.private at all, so it falls back to the AWS default of false.
  map_public_ip_on_launch = false

  tags = local.tags
}
