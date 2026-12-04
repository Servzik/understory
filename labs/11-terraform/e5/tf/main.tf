# E5: the same ConfigMap managed by Terraform (kubernetes provider, run in a container on kind's network).
terraform {
  required_providers {
    kubernetes = { source = "hashicorp/kubernetes", version = "~> 3.0" }
  }
}
provider "kubernetes" { config_path = "/kube/config" }
resource "kubernetes_config_map_v1" "tf" {
  metadata {
    name      = "tf-cm"
    namespace = "drift"
  }
  data = { colour = "blue" }
}
