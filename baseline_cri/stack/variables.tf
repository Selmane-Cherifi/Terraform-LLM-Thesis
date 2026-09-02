variable "aws_region" {
  type    = string
  default = "eu-west-1"
}

variable "domain_name" {
  type    = string
  default = "example.com"
}

variable "route53_zone_id" {
  type    = string
  default = "Z0000000000000"
}
