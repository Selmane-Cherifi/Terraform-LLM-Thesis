# 1. Provider Configuration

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



# 2. VPC Context

resource "aws_vpc" "main" {

  cidr_block           = "10.0.0.0/16"

  enable_dns_hostnames = true

  enable_dns_support   = true



  tags = {

    Name = "main-vpc"

  }

}



# 3. Internet Gateway (For Public Subnet traffic)

resource "aws_internet_gateway" "gw" {

  vpc_id = aws_vpc.main.id



  tags = {

    Name = "main-igw"

  }

}



# 4. Public Subnets

resource "aws_subnet" "public_1" {

  vpc_id                  = aws_vpc.main.id

  cidr_block              = "10.0.1.0/24"

  availability_zone       = "eu-west-1a"

  map_public_ip_on_launch = true



  tags = {

    Name = "public-subnet-1a"

  }

}



resource "aws_subnet" "public_2" {

  vpc_id                  = aws_vpc.main.id

  cidr_block              = "10.0.2.0/24"

  availability_zone       = "eu-west-1b"

  map_public_ip_on_launch = true



  tags = {

    Name = "public-subnet-1b"

  }

}



# 5. Private Subnets

resource "aws_subnet" "private_1" {

  vpc_id            = aws_vpc.main.id

  cidr_block        = "10.0.11.0/24"

  availability_zone = "eu-west-1a"



  tags = {

    Name = "private-subnet-1a"

  }

}



resource "aws_subnet" "private_2" {

  vpc_id            = aws_vpc.main.id

  cidr_block        = "10.0.12.0/24"

  availability_zone = "eu-west-1b"



  tags = {

    Name = "private-subnet-1b"

  }

}



# 6. NAT Gateway Components

# Elastic IP for the NAT Gateway

resource "aws_eip" "nat" {

  domain     = "vpc"

  depends_on = [aws_internet_gateway.gw]



  tags = {

    Name = "nat-eip"

  }

}



# NAT Gateway (placed in the first public subnet)

resource "aws_nat_gateway" "nat" {

  allocation_id = aws_eip.nat.id

  subnet_id     = aws_subnet.public_1.id



  tags = {

    Name = "main-nat-gateway"

  }



  # To ensure proper ordering, it is recommended to add an explicit dependency

  depends_on = [aws_internet_gateway.gw]

}



# 7. Route Tables & Routing Logic



# Public Route Table (Routes to Internet Gateway)

resource "aws_route_table" "public" {

  vpc_id = aws_vpc.main.id



  route {

    cidr_block = "0.0.0.0/0"

    gateway_id = aws_internet_gateway.gw.id

  }



  tags = {

    Name = "public-route-table"

  }

}



# Private Route Table (Routes to NAT Gateway)

resource "aws_route_table" "private" {

  vpc_id = aws_vpc.main.id



  route {

    cidr_block     = "0.0.0.0/0"

    nat_gateway_id = aws_nat_gateway.nat.id

  }



  tags = {

    Name = "private-route-table"

  }

}



# 8. Route Table Associations

# Associate Public Subnets to Public Route Table

resource "aws_route_table_association" "public_1" {

  subnet_id      = aws_subnet.public_1.id

  route_table_id = aws_route_table.public.id

}



resource "aws_route_table_association" "public_2" {

  subnet_id      = aws_subnet.public_2.id

  route_table_id = aws_route_table.public.id

}



# Associate Private Subnets to Private Route Table

resource "aws_route_table_association" "private_1" {

  subnet_id      = aws_subnet.private_1.id

  route_table_id = aws_route_table.private.id

}



resource "aws_route_table_association" "private_2" {

  subnet_id      = aws_subnet.private_2.id

  route_table_id = aws_route_table.private.id

}