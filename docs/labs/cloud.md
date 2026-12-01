--8<-- "labs/20-cloud/README.md"

---

Source files: D1: `labs/20-cloud/run-d1.sh`, the helper `d1.py`, the Terraform configurations `tf/cidr/main.tf` and
`tf/vpc/main.tf`, and the namespace script `net/d1-net.sh`; D2: `run-d2.sh`, `d2.py`, `tf/conn/main.tf` and
`net/d2-net.sh`; D3: `run-d3.sh`, `d3.py` and `tf/iam/main.tf`; D4: `run-d4.sh`, `d4.py` and `tf/org/main.tf`; D5: `run-d5.sh`, `d5.py` and `tf/eks/main.tf`; D6: `run-d6.sh`, `d6.py`, `tf/lb/main.tf`, `net/d6-backend.py` and `net/d6-haproxy.cfg`; D7: `run-d7.sh`, `d7.py`, `tf/edge/main.tf`, `edge.Dockerfile`, `net/d7-failover.sh` and `net/d7-cache.sh`; D8: `run-d8.sh`, `d8.py`, `tf/storage/main.tf` and `net/d8-s3.sh`; D9: `run-d9.sh`, `d9.py`, `tf/rds/main.tf` and `net/d9-upgrade.sh`; D10: `run-d10.sh`, `d10.py`, `tf/resilience/main.tf`, `net/d10-backend.py`, `net/d10-load.py` and `net/d10-haproxy.cfg`. Chapters: [D1: VPC design](../04-cloud/01-vpc-design.md),
[D2: Connectivity](../04-cloud/02-connectivity.md), [D3: IAM](../04-cloud/03-iam.md), [D4: Multi-account strategy](../04-cloud/04-multi-account.md), [D5: EKS specifics](../04-cloud/05-eks.md), [D6: Load balancers](../04-cloud/06-load-balancers.md), [D7: DNS and edge](../04-cloud/07-dns-edge.md), [D8: Storage behaviour](../04-cloud/08-storage.md), [D9: RDS and Aurora](../04-cloud/09-rds-aurora.md), [D10: Resilience](../04-cloud/10-resilience.md).
