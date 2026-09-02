terraform {

  required_version = ">= 1.5.0"



  required_providers {

    aws = {

      source  = "hashicorp/aws"

      version = ">= 5.0"

    }

  }

}



provider "aws" {

  region = "eu-west-1"

}



data "aws_availability_zones" "available" {

  state = "available"

}



locals {

  name = "example-vpc"

  azs  = slice(data.aws_availability_zones.available.names, 0, 2)



  public_subnets = [

    "10.0.1.0/24",

    "10.0.2.0/24",

  ]



  private_subnets = [

    "10.0.101.0/24",

    "10.0.102.0/24",

  ]

}



resource "aws_vpc" "this" {

  cidr_block           = "10.0.0.0/16"

  enable_dns_support   = true

  enable_dns_hostnames = true



  tags = {

    Name = local.name

  }

}



resource "aws_internet_gateway" "this" {

  vpc_id = aws_vpc.this.id



  tags = {

    Name = "${local.name}-igw"

  }

}



resource "aws_subnet" "public" {

  count = length(local.public_subnets)



  vpc_id                  = aws_vpc.this.id

  cidr_block              = local.public_subnets[count.index]

  availability_zone       = local.azs[count.index]

  map_public_ip_on_launch  = true



  tags = {

    Name = "${local.name}-public-${count.index + 1}"

    Tier = "public"

  }

}



resource "aws_subnet" "private" {

  count = length(local.private_subnets)



  vpc_id            = aws_vpc.this.id

  cidr_block        = local.private_subnets[count.index]

  availability_zone = local.azs[count.index]



  tags = {

    Name = "${local.name}-private-${count.index + 1}"

    Tier = "private"

  }

}



resource "aws_eip" "nat" {

  domain = "vpc"



  depends_on = [aws_internet_gateway.this]



  tags = {

    Name = "${local.name}-nat-eip"

  }

}



resource "aws_nat_gateway" "this" {

  allocation_id = aws_eip.nat.id

  subnet_id     = aws_subnet.public[0].id



  depends_on = [aws_internet_gateway.this]



  tags = {

    Name = "${local.name}-nat"

  }

}



resource "aws_route_table" "public" {

  vpc_id = aws_vpc.this.id



  route {

    cidr_block = "0.0.0.0/0"

    gateway_id = aws_internet_gateway.this.id

  }



  tags = {

    Name = "${local.name}-public-rt"

  }

}



resource "aws_route_table" "private" {

  vpc_id = aws_vpc.this.id



  route {

    cidr_block     = "0.0.0.0/0"

    nat_gateway_id = aws_nat_gateway.this.id

  }



  tags = {

    Name = "${local.name}-private-rt"

  }

}



resource "aws_route_table_association" "public" {

  count = length(aws_subnet.public)



  subnet_id      = aws_subnet.public[count.index].id

  route_table_id = aws_route_table.public.id

}



resource "aws_route_table_association" "private" {

  count = length(aws_subnet.private)



  subnet_id      = aws_subnet.private[count.index].id

  route_table_id = aws_route_table.private.id

}



output "vpc_id" {

  value = aws_vpc.this.id

}



output "public_subnet_ids" {

  value = aws_subnet.public[*].id

}



output "private_subnet_ids" {

  value = aws_subnet.private[*].id

}



output "nat_gateway_id" {

  value = aws_nat_gateway.this.id

}