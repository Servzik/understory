# E1: the same three files addressed by count (a list index) and by for_each (a key). Removing the
# middle name shows how each addressing scheme maps configuration to state.
terraform {
  required_version = "~> 1.17"
  required_providers {
    local = { source = "hashicorp/local", version = "2.9.1" }
  }
}

variable "names" {
  type    = list(string)
  default = ["alpha", "bravo", "charlie"]
}

resource "local_file" "by_count" {
  count    = length(var.names)
  filename = "${path.module}/count-${count.index}.txt"
  content  = var.names[count.index]
}

resource "local_file" "by_key" {
  for_each = toset(var.names)
  filename = "${path.module}/key-${each.key}.txt"
  content  = each.key
}
