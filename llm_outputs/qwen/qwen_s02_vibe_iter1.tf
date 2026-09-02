terraform {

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



# -----------------------------------------------------------------------------

# VPC

# -----------------------------------------------------------------------------

resource "aws_vpc" "main" {

  cidr_block           = "10.0.0.0/16"

  enable_dns_hostnames = true

  enable_dns_support   = true



  tags = {

    Name = "main-vpc"

  }

}



# -----------------------------------------------------------------------------

# Internet Gateway (for Public Subnet)

# -----------------------------------------------------------------------------

resource "aws_internet_gateway" "main" {

  vpc_id = aws_vpc.main.id



  tags = {

    Name = "main-igw"

  }

}



# -----------------------------------------------------------------------------

# Subnets

# -----------------------------------------------------------------------------

resource "aws_subnet" "public" {

  vpc_id                  = aws_vpc.main.id

  cidr_block              = "10.0.1.0/24"

  availability_zone       = "eu-west-1a"

  map_public_ip_on_launch = true



  tags = {

    Name = "public-subnet"

  }

}



resource "aws_subnet" "private" {

  vpc_id            = aws_vpc.main.id

  cidr_block        = "10.0.2.0/24"

  availability_zone = "eu-west-1b"



  tags = {

    Name = "private-subnet"

  }

}



# -----------------------------------------------------------------------------

# NAT Gateway (for Private Subnet Internet Access)

# -----------------------------------------------------------------------------

resource "aws_eip" "nat" {

  domain = "vpc"



  tags = {

    Name = "nat-eip"

  }

}



resource "aws_nat_gateway" "main" {

  allocation_id = aws_eip.nat.id

  subnet_id     = aws_subnet.public.id



  tags = {

    Name = "main-nat-gateway"

  }



  # Ensure the IGW is created before the NAT Gateway to avoid race conditions

  depends_on = [aws_internet_gateway.main]

}



# -----------------------------------------------------------------------------

# Route Tables

# -----------------------------------------------------------------------------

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



# -----------------------------------------------------------------------------

# Route Table Associations

# -----------------------------------------------------------------------------

resource "aws_route_table_association" "public" {

  subnet_id      = aws_subnet.public.id

  route_table_id = aws_route_table.public.id

}



resource "aws_route_table_association" "private" {

  subnet_id      = aws_subnet.private.id

  route_table_id = aws_route_table.private.id

}