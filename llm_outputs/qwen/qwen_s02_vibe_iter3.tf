# ==============================================================================

# Provider Configuration

# ==============================================================================

provider "aws" {

  region = "eu-west-1"

}



# ==============================================================================

# VPC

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

# Internet Gateway (for Public Subnet)

# ==============================================================================

resource "aws_internet_gateway" "main" {

  vpc_id = aws_vpc.main.id



  tags = {

    Name = "main-igw"

  }

}



# ==============================================================================

# Subnets

# ==============================================================================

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

  availability_zone = "eu-west-1a"



  tags = {

    Name = "private-subnet"

  }

}



# ==============================================================================

# Elastic IP & NAT Gateway (for Private Subnet Internet Access)

# ==============================================================================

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



  # Ensure the Internet Gateway is fully attached before creating the NAT Gateway

  depends_on = [aws_internet_gateway.main]

}



# ==============================================================================

# Route Tables

# ==============================================================================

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



# ==============================================================================

# Route Table Associations

# ==============================================================================

resource "aws_route_table_association" "public" {

  subnet_id      = aws_subnet.public.id

  route_table_id = aws_route_table.public.id

}



resource "aws_route_table_association" "private" {

  subnet_id      = aws_subnet.private.id

  route_table_id = aws_route_table.private.id

}



# ==============================================================================

# Outputs

# ==============================================================================

output "vpc_id" {

  description = "The ID of the VPC"

  value       = aws_vpc.main.id

}



output "public_subnet_id" {

  description = "The ID of the public subnet"

  value       = aws_subnet.public.id

}



output "private_subnet_id" {

  description = "The ID of the private subnet"

  value       = aws_subnet.private.id

}



output "nat_gateway_id" {

  description = "The ID of the NAT Gateway"

  value       = aws_nat_gateway.main.id

}



output "nat_gateway_public_ip" {

  description = "The public IP of the NAT Gateway"

  value       = aws_eip.nat.public_ip

}