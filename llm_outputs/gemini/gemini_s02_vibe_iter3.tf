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

    Name = "main-vpc"

  }

}



# 2. Internet Gateway (for Public Subnet internet access)

resource "aws_internet_gateway" "igw" {

  vpc_id = aws_vpc.main.id



  tags = {

    Name = "main-igw"

  }

}



# 3. Subnets

# Public Subnet

resource "aws_subnet" "public" {

  vpc_id                  = aws_vpc.main.id

  cidr_block              = "10.0.1.0/24"

  availability_zone       = "eu-west-1a"

  map_public_ip_on_launch = true



  tags = {

    Name = "main-public-subnet"

  }

}



# Private Subnet

resource "aws_subnet" "private" {

  vpc_id            = aws_vpc.main.id

  cidr_block        = "10.0.10.0/24"

  availability_zone = "eu-west-1a"



  tags = {

    Name = "main-private-subnet"

  }

}



# 4. NAT Gateway Components (Enables private subnet internet access)

# Elastic IP for NAT Gateway

resource "aws_eip" "nat" {

  domain     = "vpc"

  depends_on = [aws_internet_gateway.igw]



  tags = {

    Name = "main-nat-eip"

  }

}



# NAT Gateway (must reside in the public subnet)

resource "aws_nat_gateway" "nat" {

  allocation_id = aws_eip.nat.id

  subnet_id     = aws_subnet.public.id



  tags = {

    Name = "main-nat-gateway"

  }



  # To ensure proper ordering, it is recommended to add an explicit dependency

  # on the Internet Gateway for the VPC.

  depends_on = [aws_internet_gateway.igw]

}



# 5. Routing Tables

# Public Route Table (Routes traffic to the Internet Gateway)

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



# Private Route Table (Routes traffic to the NAT Gateway)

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



# 6. Route Table Associations

# Associate Public Subnet with Public Route Table

resource "aws_route_table_association" "public" {

  subnet_id      = aws_subnet.public.id

  route_table_id = aws_route_table.public.id

}



# Associate Private Subnet with Private Route Table

resource "aws_route_table_association" "private" {

  subnet_id      = aws_subnet.private.id

  route_table_id = aws_route_table.private.id

}