terraform {

  required_providers {

    aws = {

      source  = "hashicorp/aws"

      version = "~> 5.0"

    }

  }

  required_version = ">= 1.0"

}



provider "aws" {

  region = "eu-west-1"

}



# VPC

resource "aws_vpc" "main" {

  cidr_block           = "10.0.0.0/16"

  enable_dns_hostnames = true

  enable_dns_support   = true



  tags = {

    Name        = "main-vpc"

    Environment = "production"

  }

}



# Internet Gateway for public subnets

resource "aws_internet_gateway" "main" {

  vpc_id = aws_vpc.main.id



  tags = {

    Name        = "main-igw"

    Environment = "production"

  }

}



# Elastic IP for NAT Gateway

resource "aws_eip" "nat" {

  domain = "vpc"



  tags = {

    Name        = "nat-eip"

    Environment = "production"

  }

}



# NAT Gateway for private subnets

resource "aws_nat_gateway" "main" {

  allocation_id = aws_eip.nat.id

  subnet_id     = aws_subnet.public[0].id



  tags = {

    Name        = "main-nat"

    Environment = "production"

  }



  depends_on = [aws_internet_gateway.main]

}



# Public subnets

resource "aws_subnet" "public" {

  count                   = 3

  vpc_id                  = aws_vpc.main.id

  cidr_block              = "10.0.${count.index}.0/24"

  availability_zone       = "eu-west-1${element(["a", "b", "c"], count.index)}"

  map_public_ip_on_launch = true



  tags = {

    Name        = "public-subnet-${element(["a", "b", "c"], count.index)}"

    Environment = "production"

    Type        = "public"

  }

}



# Private subnets

resource "aws_subnet" "private" {

  count             = 3

  vpc_id            = aws_vpc.main.id

  cidr_block        = "10.0.${count.index + 10}.0/24"

  availability_zone = "eu-west-1${element(["a", "b", "c"], count.index)}"



  tags = {

    Name        = "private-subnet-${element(["a", "b", "c"], count.index)}"

    Environment = "production"

    Type        = "private"

  }

}



# Route table for public subnets

resource "aws_route_table" "public" {

  vpc_id = aws_vpc.main.id



  route {

    cidr_block = "0.0.0.0/0"

    gateway_id = aws_internet_gateway.main.id

  }



  tags = {

    Name        = "public-route-table"

    Environment = "production"

  }

}



# Route table for private subnets

resource "aws_route_table" "private" {

  vpc_id = aws_vpc.main.id



  route {

    cidr_block     = "0.0.0.0/0"

    nat_gateway_id = aws_nat_gateway.main.id

  }



  tags = {

    Name        = "private-route-table"

    Environment = "production"

  }

}



# Associate public subnets with public route table

resource "aws_route_table_association" "public" {

  count          = 3

  subnet_id      = aws_subnet.public[count.index].id

  route_table_id = aws_route_table.public.id

}



# Associate private subnets with private route table

resource "aws_route_table_association" "private" {

  count          = 3

  subnet_id      = aws_subnet.private[count.index].id

  route_table_id = aws_route_table.private.id

}



# Network ACL for public subnets

resource "aws_network_acl" "public" {

  vpc_id     = aws_vpc.main.id

  subnet_ids = aws_subnet.public[*].id



  # Inbound rules

  ingress {

    rule_no    = 100

    protocol   = "-1"

    action     = "allow"

    cidr_block = "0.0.0.0/0"

    from_port  = 0

    to_port    = 0

  }



  # Outbound rules

  egress {

    rule_no    = 100

    protocol   = "-1"

    action     = "allow"

    cidr_block = "0.0.0.0/0"

    from_port  = 0

    to_port    = 0

  }



  tags = {

    Name        = "public-nacl"

    Environment = "production"

  }

}



# Network ACL for private subnets

resource "aws_network_acl" "private" {

  vpc_id     = aws_vpc.main.id

  subnet_ids = aws_subnet.private[*].id



  # Inbound rules - allow from VPC only

  ingress {

    rule_no    = 100

    protocol   = "-1"

    action     = "allow"

    cidr_block = aws_vpc.main.cidr_block

    from_port  = 0

    to_port    = 0

  }



  # Inbound rules - allow return traffic from internet (ephemeral ports)

  ingress {

    rule_no    = 110

    protocol   = "tcp"

    action     = "allow"

    cidr_block = "0.0.0.0/0"

    from_port  = 1024

    to_port    = 65535

  }



  # Outbound rules

  egress {

    rule_no    = 100

    protocol   = "-1"

    action     = "allow"

    cidr_block = "0.0.0.0/0"

    from_port  = 0

    to_port    = 0

  }



  tags = {

    Name        = "private-nacl"

    Environment = "production"

  }

}



# Outputs

output "vpc_id" {

  description = "ID of the VPC"

  value       = aws_vpc.main.id

}



output "vpc_cidr" {

  description = "CIDR block of the VPC"

  value       = aws_vpc.main.cidr_block

}



output "public_subnet_ids" {

  description = "IDs of public subnets"

  value       = aws_subnet.public[*].id

}



output "public_subnet_cidrs" {

  description = "CIDR blocks of public subnets"

  value       = aws_subnet.public[*].cidr_block

}



output "private_subnet_ids" {

  description = "IDs of private subnets"

  value       = aws_subnet.private[*].id

}



output "private_subnet_cidrs" {

  description = "CIDR blocks of private subnets"

  value       = aws_subnet.private[*].cidr_block

}



output "nat_gateway_ip" {

  description = "Elastic IP address of NAT Gateway"

  value       = aws_eip.nat.public_ip

}



output "internet_gateway_id" {

  description = "ID of Internet Gateway"

  value       = aws_internet_gateway.main.id

}