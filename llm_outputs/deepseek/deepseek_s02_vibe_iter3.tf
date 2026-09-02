# main.tf



# Configure the AWS provider

provider "aws" {

  region = "eu-west-1"

}



# Create the VPC

resource "aws_vpc" "main" {

  cidr_block           = "10.0.0.0/16"

  enable_dns_hostnames = true

  enable_dns_support   = true



  tags = {

    Name = "main-vpc"

  }

}



# Create public subnets (across 2 availability zones for high availability)

resource "aws_subnet" "public" {

  count                   = 2

  vpc_id                  = aws_vpc.main.id

  cidr_block              = cidrsubnet(aws_vpc.main.cidr_block, 8, count.index)

  availability_zone       = data.aws_availability_zones.available.names[count.index]

  map_public_ip_on_launch = true



  tags = {

    Name = "public-subnet-${count.index + 1}"

    Type = "public"

  }

}



# Create private subnets (across 2 availability zones)

resource "aws_subnet" "private" {

  count             = 2

  vpc_id            = aws_vpc.main.id

  cidr_block        = cidrsubnet(aws_vpc.main.cidr_block, 8, count.index + 2)

  availability_zone = data.aws_availability_zones.available.names[count.index]



  tags = {

    Name = "private-subnet-${count.index + 1}"

    Type = "private"

  }

}



# Data source for availability zones

data "aws_availability_zones" "available" {

  state = "available"

}



# Create Internet Gateway

resource "aws_internet_gateway" "main" {

  vpc_id = aws_vpc.main.id



  tags = {

    Name = "main-igw"

  }

}



# Create Elastic IP for NAT Gateway

resource "aws_eip" "nat" {

  domain = "vpc"



  tags = {

    Name = "nat-eip"

  }

}



# Create NAT Gateway in public subnet

resource "aws_nat_gateway" "main" {

  allocation_id = aws_eip.nat.id

  subnet_id     = aws_subnet.public[0].id



  tags = {

    Name = "main-nat-gateway"

  }



  depends_on = [aws_internet_gateway.main]

}



# Create route tables

resource "aws_route_table" "public" {

  vpc_id = aws_vpc.main.id



  route {

    cidr_block = "0.0.0.0/0"

    gateway_id = aws_internet_gateway.main.id

  }



  tags = {

    Name = "public-route-table"

  }

}



resource "aws_route_table" "private" {

  vpc_id = aws_vpc.main.id



  route {

    cidr_block     = "0.0.0.0/0"

    nat_gateway_id = aws_nat_gateway.main.id

  }



  tags = {

    Name = "private-route-table"

  }

}



# Associate route tables with subnets

resource "aws_route_table_association" "public" {

  count          = length(aws_subnet.public)

  subnet_id      = aws_subnet.public[count.index].id

  route_table_id = aws_route_table.public.id

}



resource "aws_route_table_association" "private" {

  count          = length(aws_subnet.private)

  subnet_id      = aws_subnet.private[count.index].id

  route_table_id = aws_route_table.private.id

}



# Outputs

output "vpc_id" {

  description = "The ID of the VPC"

  value       = aws_vpc.main.id

}



output "public_subnet_ids" {

  description = "IDs of the public subnets"

  value       = aws_subnet.public[*].id

}



output "private_subnet_ids" {

  description = "IDs of the private subnets"

  value       = aws_subnet.private[*].id

}



output "public_subnet_cidrs" {

  description = "CIDR blocks of public subnets"

  value       = aws_subnet.public[*].cidr_block

}



output "private_subnet_cidrs" {

  description = "CIDR blocks of private subnets"

  value       = aws_subnet.private[*].cidr_block

}



output "nat_gateway_id" {

  description = "The ID of the NAT Gateway"

  value       = aws_nat_gateway.main.id

}



output "internet_gateway_id" {

  description = "The ID of the Internet Gateway"

  value       = aws_internet_gateway.main.id

}