# D12 GCP and Azure equivalents

**Reading time:** 25 minutes · **Priority:** P1 · **Last verified:** 2026-12-03
**Prerequisites:** D1 to D11 (the AWS concepts being translated).

**Progress**

- [ ] I can translate each Part D building block to GCP and Azure by name
- [ ] I can explain the behavioural differences that change a design, not just the names
- [ ] I can answer "global VPC versus regional VPC" and "how is Azure identity different" without hand-waving

## Why this exists

Interviews for multi-cloud or non-AWS roles ask the same design questions in other vocabularies, and they probe
the places where the clouds really differ: *GCP's global VPC against AWS's regional one, Azure's identity model,
GKE and AKS networking modes.* This is a documentation chapter (no lab: the handbook has no accounts on any cloud,
D-016); every behavioural difference below is from the providers' documentation, dated 2026-12-03. Product-name
mappings are approximate by nature: equivalents rarely match feature for feature.

## Mental model

```text
 AWS            account     VPC (regional)            IAM (per account) + Organizations/SCPs    EKS
 Google Cloud   project     VPC network (GLOBAL),     IAM on a hierarchy: organization >        GKE (Standard, Autopilot)
                            subnets regional          folders > projects, inherited
 Azure          subscription VNet (regional), spans   Microsoft Entra ID identities; Azure RBAC   AKS
                            all zones of its region   at management group > subscription >
                                                      resource group > resource
```

## How it actually works

### Networking (documentation)

| Concept (Part D) | AWS | Google Cloud | Azure |
|---|---|---|---|
| Private network (D1) | VPC, regional; subnets per AZ | VPC network, **global**; subnets regional | Virtual network, regional; subnets span the region's zones |
| Firewalling (D1) | Security groups, network ACLs | VPC firewall rules and firewall policies | Network security groups |
| Outbound NAT (D1) | NAT gateway per AZ | Cloud NAT | NAT Gateway |
| Peering (D2) | VPC peering, not transitive | VPC Network Peering, **not transitive** | Virtual network peering (regional and global), **nontransitive** |
| Hub and spoke (D2) | Transit Gateway | Network Connectivity Center (hub, spokes) | Hub-spoke with peering and gateway transit, Virtual WAN, Virtual Network Manager |
| Sharing a network across teams (D4) | VPC sharing via RAM | **Shared VPC**: host project, service projects | Usually hub-spoke per subscription |
| Private access to services (D2) | Gateway and interface endpoints, PrivateLink | Private Service Connect, Private Google Access | Private Endpoints (Private Link), service endpoints |

Behavioural differences that change designs:

- **Global versus regional networks.** Google's docs say VPC networks, with their routes and firewall rules, are
  global resources and subnets are regional. One VPC can span every region without peering or transit; in AWS the
  same estate is a VPC per region joined by peering or Transit Gateway (D2). The flip side: a global network is a
  global blast radius for its firewall rules and routes, so organisation-level firewall policies and careful IAM on
  network admin roles matter more.
- **Azure subnets are not zonal.** Microsoft's docs say virtual networks and subnets span all availability zones in
  a region, so there is no "subnet per AZ" layout as in AWS (D1); zonal placement is a property of the resource.
- **Peering is non-transitive everywhere.** Google's docs say VPC Network Peering does not provide transitive
  routing; Azure's hub-spoke guidance calls peering nontransitive and says spokes need their own peering (or a
  network group) to talk. The hub patterns exist in all three for this reason.
- **Shared VPC is GCP's default multi-team pattern**: a host project owns the network and service projects use its
  subnets, which separates network administration from application projects more directly than AWS's sharing.

### Identity and organisation (documentation)

| Concept (Part D) | AWS | Google Cloud | Azure |
|---|---|---|---|
| Unit of isolation and billing (D4) | Account | Project | Subscription |
| Grouping (D4) | Organizational units | Folders | Management groups (up to six levels deep) |
| Guardrails (D4) | Service control policies | Organization policies (inherited) | Azure Policy |
| Identity source (D3) | IAM users/roles, IAM Identity Center | Google identities, Cloud Identity; IAM principals | **Microsoft Entra ID** (users, groups, service principals, managed identities) |
| Authorisation (D3) | Identity and resource policies | IAM allow policies on resources, inherited down the hierarchy | Azure RBAC role assignments at a scope, inherited by child scopes |
| Machine identity (D3) | IAM roles (instance profiles) | Service accounts | Managed identities |
| Pods to cloud APIs (D5) | IRSA, EKS Pod Identity | Workload Identity Federation for GKE | Microsoft Entra Workload ID |

What is genuinely different:

- **Azure separates the directory from the resource hierarchy.** Identities live in Microsoft Entra ID; access to
  Azure resources is Azure RBAC, assigned at four scope levels (management group, subscription, resource group,
  resource) that inherit downwards, per Microsoft's scope overview. Management groups support up to 10,000 per
  directory and six levels of depth, and each management group or subscription has exactly one parent.
- **GCP binds roles on the resource hierarchy.** Google's docs describe roles and organization policies set at the
  organization or a folder being inherited by everything below; there are no per-project "IAM users" as in AWS.
- **Workload identity for Kubernetes.** GKE's Workload Identity Federation manages a workload identity pool per
  project and lets you grant IAM roles directly to a Kubernetes service account through a principal identifier of
  the form `principal://iam.googleapis.com/projects/PROJECT_NUMBER/locations/global/workloadIdentityPools/PROJECT_ID.svc.id.goog/subject/ns/NAMESPACE/sa/SERVICEACCOUNT`.
  AKS uses Microsoft Entra Workload ID with the cluster's OIDC issuer and a federated identity credential (preset on
  AKS Automatic, per Microsoft's docs). All three are the same idea as EKS IRSA: the cluster issues a token, the
  cloud trusts the cluster's issuer for named service accounts (D5, C19).

### Kubernetes services (documentation)

| | EKS (D5) | GKE | AKS |
|---|---|---|---|
| Modes | Managed node groups, Karpenter, Fargate, Auto Mode | **Standard** (you manage nodes) and **Autopilot** (Google manages nodes) | Standard and **AKS Automatic** |
| Pod IPs | VPC CNI: pod IPs from the VPC (prefix delegation) | **VPC-native** with alias IP ranges (secondary ranges); routes-based clusters also exist | **Azure CNI Overlay** (pod CIDR separate from the VNet, recommended for most), Pod Subnet or Node Subnet (flat); **kubenet retires on 31 March 2028** |
| eBPF data plane | Optional (Cilium) | GKE Dataplane V2 | Azure CNI Powered by Cilium, with any of the IPAM options |
| Billing of compute | Nodes | Standard: nodes; Autopilot: **pod-based** for general-purpose pods, node-based for some classes | Nodes |

GKE Autopilot is the sharpest difference: Google's docs say Google manages the node configuration and general-purpose
pods are billed by what they request, so right-sizing requests is directly a cost lever, as in D11 and C22, and node
pools are no longer the unit of cost. Azure CNI Overlay is the analogue of a non-VPC-routable pod range: pods get
IPs from a separate CIDR, and traffic leaving the cluster is SNAT'd to the node's IP (Microsoft's docs), which saves
VNet address space but means other VNets cannot address pods directly.

### Load balancing, DNS and edge (documentation)

| Concept (D6, D7) | AWS | Google Cloud | Azure |
|---|---|---|---|
| Global HTTP(S) entry | CloudFront + regional ALBs; Global Accelerator | **Global external Application Load Balancer**: one anycast IP worldwide | **Azure Front Door** (global layer 7) |
| Regional layer 7 | ALB | Regional external/internal Application Load Balancer | Application Gateway (and Application Gateway for Containers) |
| Layer 4 | NLB | Network Load Balancers (passthrough and proxy) | Azure Load Balancer |
| DNS-based global steering | Route 53 routing policies | Cloud DNS routing policies | Traffic Manager |

The design difference is GCP's single anycast IP fronting backends in many regions from one load balancer (Google's
docs), where AWS typically combines a global layer (CloudFront or Global Accelerator) with regional load balancers,
and Azure uses Front Door as the global layer with regional Application Gateways or Load Balancers behind it.
Microsoft's guide classifies its services along two axes, global or regional and HTTP(S) or not, which is a useful
way to answer the question for any cloud.

### Storage, databases and resilience (documentation)

| Concept (D8 to D10) | AWS | Google Cloud | Azure |
|---|---|---|---|
| Block storage | EBS (zonal) | Persistent Disk / Hyperdisk (zonal, regional options) | Managed disks (LRS zonal, ZRS zone-redundant) |
| Object storage | S3 | Cloud Storage | Blob Storage |
| Managed PostgreSQL/MySQL | RDS, Aurora | Cloud SQL, AlloyDB | Azure Database for PostgreSQL / MySQL flexible server |
| Global relational | Aurora DSQL, Aurora global databases | Spanner | Azure Cosmos DB (multi-model) |
| Zones | AZs per Region | Zones per region | Availability zones in many regions: separated groups of datacenters with independent power, cooling and networking |

Azure's reliability docs add a nuance useful in design interviews: the number of zones a region provides and the
number a given service uses need not match, so check each service's reliability guide rather than assuming three.

### Cost concepts (documentation)

AWS's Savings Plans, Reserved Instances and Spot (D11) have direct counterparts: Google's committed use discounts
and Spot VMs, and Azure's savings plan for compute, reservations and Spot Virtual Machines. The D11 method (usage
before rate, commit to a measured floor, check interruption behaviour) carries over unchanged; the prices and
flexibility rules do not, so read each provider's terms before translating numbers.

## Hands-on

No lab. Exercises on paper:

1. Redraw D1's three-AZ VPC for GCP and for Azure. Which constructs disappear, and which appear?
2. Translate D4's account structure (security, logging, shared network, workloads) into folders and projects, and into management groups and subscriptions.
3. Write the IAM binding that lets a GKE pod in namespace `shop` with service account `api` read one Cloud Storage bucket. Then the Azure equivalent with a federated identity credential.

## How it breaks

| Symptom | Cause | Fix |
|---|---|---|
| A firewall rule change affects every region | GCP VPC networks and their rules are global | Hierarchical firewall policies, least-privilege network admins, staged changes |
| Spokes cannot reach each other | Peering is non-transitive in all three clouds | Hub routing (NCC, Virtual WAN, firewall/NVA) or explicit peering |
| AKS runs out of VNet IPs | Flat pod networking | Azure CNI Overlay |
| Someone has access everywhere | Role bound high in an inherited hierarchy | Bind at the lowest scope; review inherited bindings |
| Autopilot bill surprises | Pod-based billing follows requests | Right-size requests (C22, D11) |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| GCP global VPC + Shared VPC | One network, no transit layer | Global blast radius for network changes |
| AWS regional VPCs + Transit Gateway | Regional isolation by default | Transit cost and routing to manage |
| Azure hub-spoke or Virtual WAN | Central inspection and connectivity | Hub is a dependency; peering non-transitive |
| Autopilot / AKS Automatic / EKS Auto Mode | Less node management | Less control; billing and constraints differ |

## Production and senior notes

- **Translate the failure domains, not just the names**: region, zone and network scope differ, and they decide
  blast radius.
- **Identity is where clouds differ most**: an AWS-trained instinct for per-account IAM does not transfer to
  Entra ID plus RBAC scopes, or to GCP's inherited bindings.
- **Kubernetes is the most portable layer**; the cloud edges (networking mode, workload identity, load balancer
  controllers) are not.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "A GCP VPC is regional like AWS." | VPC networks are global; subnets are regional (Google's docs). |
| "Peering through a hub gives spoke-to-spoke connectivity." | Peering is non-transitive in GCP and Azure (and AWS). |
| "Azure IAM is like AWS IAM." | Identities in Microsoft Entra ID; access through Azure RBAC at four inherited scope levels. |
| "Kubenet is a fine default on AKS." | It retires on 31 March 2028 (Microsoft's docs). |

## Interview section

### Say it out loud (about 60 seconds)

> I map the building blocks first: account, project, subscription; VPC, VPC network, VNet; IAM, IAM on a hierarchy,
> Entra ID plus RBAC. Then the differences that change designs. A GCP VPC is global with regional subnets, so one
> network spans regions without transit, and Shared VPC separates network ownership from projects. Azure VNets are
> regional, subnets span zones, and peering is nontransitive, so hub-spoke or Virtual WAN. Identity: Entra ID holds
> identities and Azure RBAC grants at management group, subscription, resource group or resource, inherited down.
> For Kubernetes: GKE VPC-native or Autopilot with pod-based billing, AKS with CNI Overlay since kubenet retires in
> 2028, and workload identity federation in all three.

### Fundamental

**Q1. What is the GCP equivalent of an AWS account, and of an OU?** A project; folders.

### Senior

**Q2. Global VPC versus regional VPC: what changes in a multi-region design?** In GCP one network spans regions with
regional subnets and global routes and firewall rules; in AWS you join regional VPCs with peering or Transit
Gateway. GCP needs less plumbing but has a bigger blast radius for network changes.

**Q3. How does an AKS pod authenticate to Key Vault?** Microsoft Entra Workload ID: the cluster's OIDC issuer, a
Kubernetes service account, and a federated identity credential on a managed identity or app registration that
has an Azure RBAC role on the vault.

### Staff

**Q4. You run on AWS and must add Azure for one product. What do you standardise and what do you not?**
Standardise Kubernetes manifests, CI/CD, observability, policy as code and the platform API; keep per-cloud the
networking, identity federation, load balancer integration and data services, each designed natively with its own
failure domains and costs.

## One-screen cheat sheet

| | AWS | GCP | Azure |
|---|---|---|---|
| Container of resources | account | project | subscription (in management groups) |
| Network | regional VPC | **global** VPC, regional subnets | regional VNet, subnets span zones |
| Peering | non-transitive | non-transitive | nontransitive |
| Hub | Transit Gateway | Network Connectivity Center | Virtual WAN, hub-spoke |
| Identity | IAM | IAM on org > folders > projects | Entra ID + Azure RBAC (4 scopes) |
| Pod identity | IRSA / Pod Identity | Workload Identity Federation | Entra Workload ID |
| Kubernetes | EKS | GKE Standard/Autopilot (pod billing) | AKS (CNI Overlay; kubenet retires 2028-03-31) |
| Global L7 | CloudFront/Global Accelerator + ALB | Global external Application LB (anycast) | Front Door |

## Self-check

1. Why does a GCP design often need no transit layer between regions?
2. Where is an Azure role assigned, and how does it reach a resource?

<details markdown="1"><summary>Answers</summary>

1. VPC networks are global; subnets in different regions are in the same network.
2. At management group, subscription, resource group or resource scope; assignments at a scope are inherited by its
   children.

</details>

## Sources

- Google Cloud docs: VPC networks <https://cloud.google.com/vpc/docs/vpc>; VPC Network Peering
  <https://cloud.google.com/vpc/docs/vpc-peering>; Shared VPC <https://cloud.google.com/vpc/docs/shared-vpc>; Resource
  hierarchy <https://cloud.google.com/resource-manager/docs/cloud-platform-resource-hierarchy>; Network Connectivity
  Center <https://cloud.google.com/network-connectivity/docs/network-connectivity-center/concepts/overview>
- Google Cloud docs: Workload Identity Federation for GKE <https://cloud.google.com/kubernetes-engine/docs/concepts/workload-identity>;
  Autopilot overview <https://cloud.google.com/kubernetes-engine/docs/concepts/autopilot-overview>; VPC-native clusters
  <https://cloud.google.com/kubernetes-engine/docs/concepts/alias-ips>; Cloud Load Balancing overview
  <https://cloud.google.com/load-balancing/docs/load-balancing-overview>
- Microsoft docs: Virtual networks <https://learn.microsoft.com/en-us/azure/virtual-network/virtual-networks-overview>;
  Virtual network peering <https://learn.microsoft.com/en-us/azure/virtual-network/virtual-network-peering-overview>;
  Hub-spoke topology <https://learn.microsoft.com/en-us/azure/architecture/networking/architecture/hub-spoke>; Azure RBAC
  scope <https://learn.microsoft.com/en-us/azure/role-based-access-control/scope-overview>; Management groups
  <https://learn.microsoft.com/en-us/azure/governance/management-groups/overview>
- Microsoft docs: AKS CNI networking overview <https://learn.microsoft.com/en-us/azure/aks/concepts-network-cni-overview>;
  kubenet (retirement notice) <https://learn.microsoft.com/en-us/azure/aks/configure-kubenet>; Workload ID on AKS
  <https://learn.microsoft.com/en-us/azure/aks/workload-identity-overview>; Load balancing options
  <https://learn.microsoft.com/en-us/azure/architecture/guide/technology-choices/load-balancing-overview>; Availability
  zones <https://learn.microsoft.com/en-us/azure/reliability/availability-zones-overview>
