terraform {

  required_version = ">= 1.6.0"



  required_providers {

    aws = {

      source = "hashicorp/aws"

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

  vpc_cidr = "10.0.0.0/16"



  # Use the first 3 AZs in eu-west-1

  azs = slice(data.aws_availability_zones.available.names, 0, 3)



  public_subnet_cidrs = [

    "10.0.0.0/24",

    "10.0.1.0/24",

    "10.0.2.0/24",

  ]



  private_subnet_cidrs = [

    "10.0.10.0/24",

    "10.0.11.0/24",

    "10.0.12.0/24",

  ]

}



resource "aws_vpc" "main" {

  cidr_block           = local.vpc_cidr

  enable_dns_support   = true

  enable_dns_hostnames = true



  tags = {

    Name = "main-vpc"

  }

}



resource "aws_internet_gateway" "igw" {

  vpc_id = aws_vpc.main.id



  tags = {

    Name = "main-igw"

  }

}



resource "aws_subnet" "public" {

  count                   = length(local.azs)

  vpc_id                  = aws_vpc.main.id

  availability_zone       = local.azs[count.index]

  cidr_block              = local.public_subnet_cidrs[count.index]

  map_public_ip_on_launch = true



  tags = {

    Name = "public-${local.azs[count.index]}"

    Tier = "public"

  }

}



resource "aws_subnet" "private" {

  count                   = length(local.azs)

  vpc_id                  = aws_vpc.main.id

  availability_zone       = local.azs[count.index]

  cidr_block              = local.private_subnet_cidrs[count.index]

  map_public_ip_on_launch = false



  tags = {

    Name = "private-${local.azs[count.index]}"

    Tier = "private"

  }

}



resource "aws_route_table" "public" {

  vpc_id = aws_vpc.main.id



  route {

    cidr_block = "0.0.0.0/0"

    gateway_id  = aws_internet_gateway.igw.id

  }



  tags = {

    Name = "public-rt"

  }

}



resource "aws_route_table_association" "public" {

  count          = length(local.azs)

  subnet_id      = aws_subnet.public[count.index].id

  route_table_id = aws_route_table.public.id

}



resource "aws_eip" "nat" {

  domain = "vpc"



  depends_on = [aws_internet_gateway.igw]



  tags = {

    Name = "nat-eip"

  }

}



resource "aws_nat_gateway" "nat" {

  allocation_id = aws_eip.nat.id

  subnet_id     = aws_subnet.public[0].id



  depends_on = [aws_internet_gateway.igw]



  tags = {

    Name = "nat-gateway"

  }

}



resource "aws_route_table" "private" {

  vpc_id = aws_vpc.main.id



  route {

    cidr_block     = "0.0.0.0/0"

    nat_gateway_id  = aws_nat_gateway.nat.id

  }



  tags = {

    Name = "private-rt"

  }

}



resource "aws_route_table_association" "private" {

  count          = length(local.azs)

  subnet_id      = aws_subnet.private[count.index].id

  route_table_id = aws_route_table.private.id

}