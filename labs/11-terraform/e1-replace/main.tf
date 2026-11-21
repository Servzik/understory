# E1: replacement order. Two terraform_data resources that are replaced when var.rev changes
# (triggers_replace); each logs its create and destroy to its own log (plain.log, cbd.log). One uses
# create_before_destroy. A third has only input = var.rev, as a control: a change to input alone is an
# in-place update.
terraform {
  required_version = "~> 1.17"
}

variable "rev" {
  type    = string
  default = "1"
}

resource "terraform_data" "plain" {
  input            = var.rev
  triggers_replace = var.rev
  provisioner "local-exec" {
    command = "echo create plain rev=${self.input} >> plain.log; sleep 1"
  }
  provisioner "local-exec" {
    when    = destroy
    command = "echo destroy plain rev=${self.input} >> plain.log; sleep 1"
  }
}

resource "terraform_data" "cbd" {
  input            = var.rev
  triggers_replace = var.rev
  provisioner "local-exec" {
    command = "echo create cbd rev=${self.input} >> cbd.log; sleep 1"
  }
  provisioner "local-exec" {
    when    = destroy
    command = "echo destroy cbd rev=${self.input} >> cbd.log; sleep 1"
  }
  lifecycle {
    create_before_destroy = true
  }
}

resource "terraform_data" "inplace" {
  input = var.rev
}
