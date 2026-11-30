# Part D cheat sheet: cloud (AWS)

Sections are added as each Part D chapter is written. Written so far: D1.

## D1 VPC design

**The 60-second version.** Route tables make subnets public (internet gateway), private (NAT gateway, egress-only
gateway for IPv6) or isolated (no default route). Allocate CIDRs largest first; AWS keeps 5 addresses per subnet;
size EKS subnets for pods. Security groups are stateful, NACLs stateless (open ephemeral ports inbound). NAT gateways
are zonal (one per AZ), charge per hour and per GB, and run out per destination. Plan does not validate CIDRs.

| | |
|---|---|
| Sizes | /16 to /28; 5 reserved: /24 251, /19 8187 usable; IPv6 /56 VPC, /64 subnets |
| Order (measured) | small first skipped 7424 addresses; largest first none |
| Plan (measured) | overlapping and out-of-range subnets planned, exit code 2 |
| NAT | zonal; 55,000 per destination per address; 5 to 100 Gbps; analogue: 100 of 130 with 100 ports |
| NACL | stateless; inbound 1024-65535 for replies (this kernel: 32768-60999) |
| EKS | max pods = ENIs x (IPs per ENI - 1) + 2; prefix mode needs whole /28s |
