variable "env" {
  type    = string
  default = "dev"
}
locals {
  ssh_cidr = var.env == "prod" ? "10.0.0.0/8" : "0.0.0.0/0"
}
resource "aws_security_group" "ssh" {
  name   = "ssh"
  vpc_id = "vpc-0123456789abcdef0"
  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["10.0.0.0/8"]
  }
  ingress {
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = [local.ssh_cidr]
  }
}
