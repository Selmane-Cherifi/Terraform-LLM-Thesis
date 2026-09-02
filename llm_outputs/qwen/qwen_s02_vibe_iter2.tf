# ==============================================================================

# Provider Configuration

# ==============================================================================

provider "aws" {

  region = "eu-west-1"

}



# ==============================================================================

# VPC Configuration

# ==============================================================================

resource "aws_vpc" "main" {

  cidr_block           = "10.0.0.0/16"

  enable_dns_hostnames = true

  enable_dns_support   = true



  tags = {

    Name = "main-vpc"

  }

}



# ==============================================================================

# Internet Gateway (for Public Subnets)

# ==============================================================================

resource "aws_internet_gateway" "main" {

  vpc_id = aws_vpc.main.id



  tags = {

    Name = "main-igw"

  }

}



# ==============================================================================

# Public Subnets

# ==============================================================================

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



# ==============================================================================

# Private Subnets

# ==============================================================================

resource "aws_subnet" "private_1" {

  vpc_id            = aws_vpc.main.id

  cidr_block        = "10.0.3.0/24"

  availability_zone = "eu-west-1a"



  tags = {

    Name = "private-subnet-1a"

  }

}



resource "aws_subnet" "private_2" {

  vpc_id            = aws_vpc.main.id

  cidr_block        = "10.0.4.0/24"

  availability_zone = "eu-west-1b"



  tags = {

    Name = "private-subnet-1b"

  }

}



# ==============================================================================

# Elastic IP for NAT Gateway

# ==============================================================================

resource "aws_eip" "nat" {

  domain = "vpc"



  tags = {

    Name = "nat-eip"

  }

}



# ==============================================================================

# NAT Gateway (for Private Subnets to reach the internet)

# ==============================================================================

resource "aws_nat_gateway" "main" {

  allocation_id = aws_eip.nat.id

  subnet_id     = aws_subnet.public_1.id # NAT Gateway must be in a public subnet



  tags = {

    Name = "main-nat-gateway"

  }



  # Ensure the Internet Gateway is created first

  depends_on = [aws_internet_gateway.main]

}



# ==============================================================================

# Route Tables

# ==============================================================================



# Public Route Table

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



# Private Route Table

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



# ==============================================================================

# Route Table Associations

# ==============================================================================



# Associate Public Subnets with Public Route Table

resource "aws_route_table_association" "public_1" {

  subnet_id      = aws_subnet.public_1.id

  route_table_id = aws_route_table.public.id

}



resource "aws_route_table_association" "public_2" {

  subnet_id      = aws_subnet.public_2.id

  route_table_id = aws_route_table.public.id

}



# Associate Private Subnets with Private Route Table

resource "aws_route_table_association" "private_1" {

  subnet_id      = aws_subnet.private_1.id

  route_table_id = aws_route_table.private.id

}



resource "aws_route_table_association" "private_2" {

  subnet_id      = aws_subnet.private_2.id

  route_table_id = aws_route_table.private.id

}



# ==============================================================================

# Outputs

# ==============================================================================

output "vpc_id" {

  description = "The ID of the VPC"

  value       = aws_vpc.main.id

}



output "public_subnet_ids" {

  description = "List of IDs of the public subnets"

  value       = [aws_subnet.public_1.id, aws_subnet.public_2.id]

}



output "private_subnet_ids" {

  description = "List of IDs of the private subnets"

  value       = [aws_subnet.private_1.id, aws_subnet.private_2.id]

}



output "nat_gateway_id" {

  description = "The ID of the NAT Gateway"

  value       = aws_nat_gateway.main.id

}