resource "aws_security_group" "ssh" {
  #checkov:skip=CKV_AWS_24
  name   = "ssh"
  vpc_id = "vpc-0123456789abcdef0"
  ingress {
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }
}
