terraform {

  required_version = ">= 1.0.0"

  required_providers {

    aws = {

      source  = "hashicorp/aws"

      version = "~> 5.0"

    }

  }

}



# Configure the AWS Provider

provider "aws" {

  region = "eu-west-1"

}



# 1. VPC Configuration

resource "aws_vpc" "main" {

  cidr_block           = "10.0.0.0/16"

  enable_dns_hostnames = true

  enable_dns_support   = true



  tags = {

    Name        = "main-vpc"

    Environment = "Production"

  }

}



# 2. Internet Gateway (for Public Subnet outbound/inbound traffic)

resource "aws_internet_gateway" "igw" {

  vpc_id = aws_vpc.main.id



  tags = {

    Name = "main-igw"

  }

}



# 3. Public Subnets (Spread across 2 Availability Zones for High Availability)

resource "aws_subnet" "public_1" {

  vpc_id                  = aws_vpc.main.id

  cidr_block              = "10.0.1.0/24"

  availability_zone       = "eu-west-1a"

  map_public_ip_on_launch = true



  tags = {

    Name = "public-subnet-eu-west-1a"

  }

}



resource "aws_subnet" "public_2" {

  vpc_id                  = aws_vpc.main.id

  cidr_block              = "10.0.2.0/24"

  availability_zone       = "eu-west-1b"

  map_public_ip_on_launch = true



  tags = {

    Name = "public-subnet-eu-west-1b"

  }

}



# 4. Private Subnets

resource "aws_subnet" "private_1" {

  vpc_id            = aws_vpc.main.id

  cidr_block        = "10.0.11.0/24"

  availability_zone = "eu-west-1a"



  tags = {

    Name = "private-subnet-eu-west-1a"

  }

}



resource "aws_subnet" "private_2" {

  vpc_id            = aws_vpc.main.id

  cidr_block        = "10.0.12.0/24"

  availability_zone = "eu-west-1b"



  tags = {

    Name = "private-subnet-eu-west-1b"

  }

}



# 5. Elastic IP for NAT Gateway

resource "aws_eip" "nat" {

  domain     = "vpc"

  depends_on = [aws_internet_gateway.igw]



  tags = {

    Name = "nat-gateway-eip"

  }

}



# 6. NAT Gateway (Placed in the first public subnet)

resource "aws_nat_gateway" "nat" {

  allocation_id = aws_eip.nat.id

  subnet_id     = aws_subnet.public_1.id



  tags = {

    Name = "main-nat-gateway"

  }



  # To ensure proper ordering, it is recommended to add an explicit dependency

  # on the Internet Gateway for the VPC.

  depends_on = [aws_internet_gateway.igw]

}



# 7. Route Table for Public Subnets (Routes traffic via the Internet Gateway)

resource "aws_route_table" "public" {

  vpc_id = aws_vpc.main.id



  route {

    cidr_block = "0.0.0.0/0"

    gateway_id = aws_internet_gateway.igw.id

  }



  tags = {

    Name = "public-route-table"

  }

}



# 8. Route Table for Private Subnets (Routes traffic via the NAT Gateway)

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



# 9. Public Route Table Associations

resource "aws_route_table_association" "public_1" {

  subnet_id      = aws_subnet.public_1.id

  route_table_id = aws_route_table.public.id

}



resource "aws_route_table_association" "public_2" {

  subnet_id      = aws_subnet.public_2.id

  route_table_id = aws_route_table.public.id

}



# 10. Private Route Table Associations

resource "aws_route_table_association" "private_1" {

  subnet_id      = aws_subnet.private_1.id

  route_table_id = aws_route_table.private.id

}



resource "aws_route_table_association" "private_2" {

  subnet_id      = aws_subnet.private_2.id

  route_table_id = aws_route_table.private.id

}