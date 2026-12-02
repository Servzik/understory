module "ssh" {
  source              = "terraform-aws-modules/security-group/aws//modules/ssh"
  version             = "5.3.1"
  name                = "ssh"
  vpc_id              = "vpc-0123456789abcdef0"
  ingress_cidr_blocks = ["0.0.0.0/0"]
}
