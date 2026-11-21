# E1: a small stack with real dependencies: a random name, a Docker network and image, a container on
# that network, and a local file that records the container's ID. Used for the graph, the provider
# protocol, "known after apply", and drift.
terraform {
  required_version = "~> 1.17"
  required_providers {
    docker = { source = "kreuzwerker/docker", version = "4.7.0" }
    random = { source = "hashicorp/random", version = "3.9.1" }
    local  = { source = "hashicorp/local", version = "2.9.1" }
  }
}

provider "docker" {
  host = "unix:///var/run/docker.sock"
}

resource "random_pet" "suffix" {
  length = 2
}

resource "docker_network" "net" {
  name = "e1-net-${random_pet.suffix.id}"
  labels {
    label = "e1"
    value = "lab"
  }
}

resource "docker_image" "busybox" {
  name         = "busybox:1.37"
  keep_locally = true
}

resource "docker_container" "web" {
  name    = "e1-web-${random_pet.suffix.id}"
  image   = docker_image.busybox.image_id
  command = ["sleep", "3600"]
  networks_advanced {
    name = docker_network.net.id
  }
  labels {
    label = "e1"
    value = "lab"
  }
}

resource "local_file" "inventory" {
  filename = "${path.module}/inventory.txt"
  content  = "web ${docker_container.web.id} on ${docker_network.net.name}\n"
}

output "container_name" {
  value = docker_container.web.name
}
