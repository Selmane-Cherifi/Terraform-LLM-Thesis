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

  region = "eu-west-1"

}



# VPC

resource "aws_vpc" "main" {

  cidr_block           = "10.0.0.0/16"

  enable_dns_hostnames = true

  enable_dns_support   = true



  tags = {

    Name = "main-vpc"

  }

}



# Internet Gateway

resource "aws_internet_gateway" "main" {

  vpc_id = aws_vpc.main.id



  tags = {

    Name = "main-igw"

  }

}



# Public Subnets (across two AZs)

resource "aws_subnet" "public" {

  count             = 2

  vpc_id            = aws_vpc.main.id

  cidr_block        = cidrsubnet(aws_vpc.main.cidr_block, 8, count.index) # 10.0.0.0/24, 10.0.1.0/24

  availability_zone = data.aws_availability_zones.available.names[count.index]

  map_public_ip_on_launch = true



  tags = {

    Name = "public-subnet-${count.index + 1}"

  }

}



# Private Subnets (across two AZs)

resource "aws_subnet" "private" {

  count             = 2

  vpc_id            = aws_vpc.main.id

  cidr_block        = cidrsubnet(aws_vpc.main.cidr_block, 8, count.index + 2) # 10.0.2.0/24, 10.0.3.0/24

  availability_zone = data.aws_availability_zones.available.names[count.index]



  tags = {

    Name = "private-subnet-${count.index + 1}"

  }

}



# Elastic IP for NAT Gateway

resource "aws_eip" "nat" {

  domain = "vpc"



  tags = {

    Name = "nat-eip"

  }

}



# NAT Gateway (placed in the first public subnet)

resource "aws_nat_gateway" "main" {

  allocation_id = aws_eip.nat.id

  subnet_id     = aws_subnet.public[0].id



  tags = {

    Name = "main-nat-gw"

  }



  depends_on = [aws_internet_gateway.main]

}



# Route Table for Public Subnets

resource "aws_route_table" "public" {

  vpc_id = aws_vpc.main.id



  route {

    cidr_block = "0.0.0.0/0"

    gateway_id = aws_internet_gateway.main.id

  }



  tags = {

    Name = "public-rt"

  }

}



# Route Table for Private Subnets

resource "aws_route_table" "private" {

  vpc_id = aws_vpc.main.id



  route {

    cidr_block     = "0.0.0.0/0"

    nat_gateway_id = aws_nat_gateway.main.id

  }



  tags = {

    Name = "private-rt"

  }

}



# Associate Public Subnets with Public Route Table

resource "aws_route_table_association" "public" {

  count          = length(aws_subnet.public)

  subnet_id      = aws_subnet.public[count.index].id

  route_table_id = aws_route_table.public.id

}



# Associate Private Subnets with Private Route Table

resource "aws_route_table_association" "private" {

  count          = length(aws_subnet.private)

  subnet_id      = aws_subnet.private[count.index].id

  route_table_id = aws_route_table.private.id

}



# Data source for availability zones

data "aws_availability_zones" "available" {

  state = "available"

}



# Outputs (optional but helpful)

output "vpc_id" {

  value = aws_vpc.main.id

}



output "public_subnet_ids" {

  value = aws_subnet.public[*].id

}



output "private_subnet_ids" {

  value = aws_subnet.private[*].id

}



output "nat_gateway_id" {

  value = aws_nat_gateway.main.id

}