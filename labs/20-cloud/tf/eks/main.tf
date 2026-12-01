# D5 lab, section 1: an EKS cluster planned with the AWS provider and no AWS account (DECISIONS.md D-016). Nothing is
# ever applied. Two modes:
#   mode = "managed": a cluster with a managed node group, the core add-ons (VPC CNI with prefix delegation, CoreDNS,
#                     kube-proxy, the Pod Identity agent), an access entry for a platform role and a Pod Identity
#                     association for one workload
#   mode = "auto":    the same cluster in EKS Auto Mode: compute, block storage and load balancing managed by EKS; no
#                     node group and no core add-ons to install (auto_partial = true leaves block storage off)
# The subnets are given as IDs (fictional) so the plan does not need the VPC from D1.

terraform {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "6.74.0"
    }
  }
}

provider "aws" {
  region                      = "eu-west-1"
  access_key                  = "lab-not-a-key"
  secret_key                  = "lab-not-a-secret"
  skip_credentials_validation = true
  skip_requesting_account_id  = true
  skip_metadata_api_check     = true
  skip_region_validation      = true
}

variable "mode" {
  type    = string
  default = "managed"
  validation {
    condition     = contains(["managed", "auto"], var.mode)
    error_message = "mode is managed or auto."
  }
}

variable "auto_partial" {
  description = "auto mode with block storage left off (compute on): an inconsistent Auto Mode setup"
  type        = bool
  default     = false
}

variable "k8s_version" {
  type    = string
  default = "1.37" # the newest version in standard support on 2026-12-01 (EKS documentation)
}

locals {
  auto    = var.mode == "auto"
  subnets = ["subnet-0aaaaaaaaaaaaaaa1", "subnet-0aaaaaaaaaaaaaaa2", "subnet-0aaaaaaaaaaaaaaa3"]
  account = "111122223333"
}

data "aws_iam_policy_document" "cluster_trust" {
  statement {
    actions = ["sts:AssumeRole", "sts:TagSession"]
    principals {
      type        = "Service"
      identifiers = ["eks.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "cluster" {
  name               = "lab-eks-cluster"
  assume_role_policy = data.aws_iam_policy_document.cluster_trust.json
}

resource "aws_iam_role_policy_attachment" "cluster" {
  for_each = toset(local.auto ? ["AmazonEKSClusterPolicy", "AmazonEKSComputePolicy", "AmazonEKSBlockStoragePolicy",
  "AmazonEKSLoadBalancingPolicy", "AmazonEKSNetworkingPolicy"] : ["AmazonEKSClusterPolicy"])
  role       = aws_iam_role.cluster.name
  policy_arn = "arn:aws:iam::aws:policy/${each.key}"
}

resource "aws_eks_cluster" "c" {
  name     = "lab"
  version  = var.k8s_version
  role_arn = aws_iam_role.cluster.arn

  vpc_config {
    subnet_ids              = local.subnets
    endpoint_private_access = true
    endpoint_public_access  = false
  }

  access_config {
    authentication_mode = "API" # access entries only, no aws-auth ConfigMap
  }

  bootstrap_self_managed_addons = local.auto ? false : true

  dynamic "compute_config" {
    for_each = local.auto ? [1] : []
    content {
      enabled       = true
      node_pools    = ["general-purpose", "system"]
      node_role_arn = aws_iam_role.node.arn
    }
  }
  dynamic "storage_config" {
    for_each = local.auto ? [1] : []
    content {
      block_storage {
        enabled = !var.auto_partial
      }
    }
  }
  dynamic "kubernetes_network_config" {
    for_each = local.auto ? [1] : []
    content {
      elastic_load_balancing {
        enabled = true
      }
    }
  }

  depends_on = [aws_iam_role_policy_attachment.cluster]
}

data "aws_iam_policy_document" "node_trust" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "node" {
  name               = "lab-eks-node"
  assume_role_policy = data.aws_iam_policy_document.node_trust.json
}

resource "aws_iam_role_policy_attachment" "node" {
  for_each = toset(local.auto ? ["AmazonEKSWorkerNodeMinimalPolicy", "AmazonEC2ContainerRegistryPullOnly"] : [
  "AmazonEKSWorkerNodePolicy", "AmazonEKS_CNI_Policy", "AmazonEC2ContainerRegistryReadOnly"])
  role       = aws_iam_role.node.name
  policy_arn = "arn:aws:iam::aws:policy/${each.key}"
}

# ---- managed mode only: a node group and the core add-ons ----
resource "aws_eks_node_group" "general" {
  count           = local.auto ? 0 : 1
  cluster_name    = aws_eks_cluster.c.name
  node_group_name = "general"
  node_role_arn   = aws_iam_role.node.arn
  subnet_ids      = local.subnets
  instance_types  = ["m5.large"]
  scaling_config {
    min_size     = 3
    desired_size = 3
    max_size     = 12
  }
  update_config {
    max_unavailable = 1
  }
}

resource "aws_eks_addon" "core" {
  for_each     = local.auto ? {} : { vpc-cni = true, coredns = true, kube-proxy = true, eks-pod-identity-agent = true }
  cluster_name = aws_eks_cluster.c.name
  addon_name   = each.key
  # the VPC CNI's settings are environment variables of its daemon set, passed as add-on configuration
  configuration_values = each.key == "vpc-cni" ? jsonencode({ env = { ENABLE_PREFIX_DELEGATION = "true", WARM_PREFIX_TARGET = "1" } }) : null
}

# ---- access: an IAM role mapped to a Kubernetes access policy, cluster-wide ----
resource "aws_eks_access_entry" "platform" {
  cluster_name  = aws_eks_cluster.c.name
  principal_arn = "arn:aws:iam::${local.account}:role/platform-admin"
}

resource "aws_eks_access_policy_association" "platform" {
  cluster_name  = aws_eks_cluster.c.name
  principal_arn = aws_eks_access_entry.platform.principal_arn
  policy_arn    = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy"
  access_scope {
    type = "cluster"
  }
}

# ---- a workload's AWS identity through EKS Pod Identity ----
data "aws_iam_policy_document" "pod_trust" {
  statement {
    actions = ["sts:AssumeRole", "sts:TagSession"]
    principals {
      type        = "Service"
      identifiers = ["pods.eks.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "app" {
  name               = "lab-app-s3-reader"
  assume_role_policy = data.aws_iam_policy_document.pod_trust.json
}

resource "aws_eks_pod_identity_association" "app" {
  cluster_name    = aws_eks_cluster.c.name
  namespace       = "shop"
  service_account = "catalog"
  role_arn        = aws_iam_role.app.arn
}
