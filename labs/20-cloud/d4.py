"""D4 lab helper (Python standard library only; reuses d3.py's model of AWS's documented evaluation logic).

  d4.py plan PLAN_JSON
      from `terraform show -json`: resources to create, accounts by OU, duplicate account emails, the planned SCPs and
      RCP with their sizes, and policies attached per target (counting the AWS-managed full-access policy every
      target keeps) against AWS Organizations' documented quotas
  d4.py guardrails PLAN_JSON
      the planned SCPs and RCP evaluated along each account's path (root, OUs, account) with d3.py's model, for a
      fixed set of requests; the management account gets no SCPs, as AWS documents
"""
import json, sys
from collections import Counter

import d3

# AWS Organizations quotas ("Quotas and service limits for AWS Organizations", saved 2026-12-01). Directly attached
# policies only; the full-access policy counts (RCPFullAWSAccess explicitly). Size: every character as saved; through
# the API (Terraform) whitespace is kept, only the console strips it.
QUOTA = {"SERVICE_CONTROL_POLICY": {"attached": 10, "size": 10240}, "RESOURCE_CONTROL_POLICY": {"attached": 5, "size": 5120}}
PATHS = {"prod": ["root", "workloads", "prod"], "nonprod": ["root", "workloads", "nonprod"], "sandbox": ["root", "sandbox"],
         "security": ["root", "security"], "infrastructure": ["root", "infrastructure"], "suspended": ["root", "suspended"],
         "policy-staging": ["root", "policy-staging"]}


def load(path):
    p = json.load(open(path))
    return [rc for rc in p.get("resource_changes", []) if "create" in rc["change"]["actions"]]


def org(rcs):
    accounts = {rc["index"]: {"ou": rc["change"]["after"]["tags"]["ou"], "email": rc["change"]["after"]["email"]}
                for rc in rcs if rc["type"] == "aws_organizations_account"}
    pols = {}
    for rc in rcs:
        if rc["type"] == "aws_organizations_policy":
            a = rc["change"]["after"]
            pols[a["name"]] = {"type": a["type"], "content": a["content"], "doc": json.loads(a["content"])}
    scp_at = [rc["index"].split(":") for rc in rcs if rc["type"] == "aws_organizations_policy_attachment" and rc["name"] == "scp"]
    rcp_at = [["root", n] for n, v in pols.items() if v["type"] == "RESOURCE_CONTROL_POLICY"]
    return accounts, pols, scp_at, rcp_at


def cmd_plan(path):
    rcs = load(path)
    accounts, pols, scp_at, rcp_at = org(rcs)
    emails = Counter(a["email"] for a in accounts.values())
    per_target = Counter(t for t, _ in scp_at)
    sizes = {n: {"type": v["type"][0:3], "chars": len(v["content"]), "quota": QUOTA[v["type"]]["size"],
                 "chars_minified": len(json.dumps(v["doc"], separators=(",", ":")))} for n, v in sorted(pols.items())}
    rcp_per_target = Counter(t for t, _ in rcp_at)
    print(json.dumps({
        "creates": dict(sorted(Counter(rc["type"] for rc in rcs).items())), "total": len(rcs),
        "accounts_by_ou": dict(sorted(Counter(a["ou"] for a in accounts.values()).items())),
        "duplicate_emails": sorted(e for e, n in emails.items() if n > 1),
        "policy_sizes": sizes, "largest_share": round(max(v["chars"] / v["quota"] for v in sizes.values()), 3),
        "within_size": all(v["chars"] <= v["quota"] for v in sizes.values()),
        # every target keeps its full-access policy, which counts towards the quota
        "scps_per_target": {t: n + 1 for t, n in sorted(per_target.items())}, "scp_quota": QUOTA["SERVICE_CONTROL_POLICY"]["attached"],
        "rcps_per_target": {t: n + 1 for t, n in sorted(rcp_per_target.items())}, "rcp_quota": QUOTA["RESOURCE_CONTROL_POLICY"]["attached"]}))


ROLE = "arn:aws:iam::%s:role/%s"


def cmd_guardrails(path):
    rcs = load(path)
    accounts, pols, scp_at, rcp_at = org(rcs)
    lvl = {}
    for t, n in scp_at:
        lvl.setdefault(t, []).append(pols[n]["doc"])

    def scps_for(ou):
        # FullAWSAccess at every level (AWS attaches it by default), plus what the plan attaches; the account level last
        return [[d3.FULL] + lvl.get(level, []) for level in PATHS[ou]] + [[d3.FULL]]

    cols = [("payments-prod", "prod"), ("payments-sandbox", "sandbox"), ("log-archive", "security"),
            ("suspended", "suspended"), ("management", None)]
    reqs = [
        # every request carries aws:RequestedRegion, as real ones do; without it the region SCP's negated condition is true
        ("leave the organization", "organizations:LeaveOrganization", "*", "admin", {"aws:RequestedRegion": "us-east-1"}),
        ("stop the CloudTrail trail", "cloudtrail:StopLogging", "*", "admin", {"aws:RequestedRegion": "eu-west-1"}),
        ("stop the trail as break-glass", "cloudtrail:StopLogging", "*", "break-glass", {"aws:RequestedRegion": "eu-west-1"}),
        ("t3.micro in eu-west-1", "ec2:RunInstances", "arn:aws:ec2:eu-west-1:1:instance/i-1", "admin",
         {"aws:RequestedRegion": "eu-west-1", "ec2:InstanceType": "t3.micro"}),
        ("t3.micro in us-east-1", "ec2:RunInstances", "arn:aws:ec2:us-east-1:1:instance/i-1", "admin",
         {"aws:RequestedRegion": "us-east-1", "ec2:InstanceType": "t3.micro"}),
        ("m5.24xlarge in eu-west-1", "ec2:RunInstances", "arn:aws:ec2:eu-west-1:1:instance/i-1", "admin",
         {"aws:RequestedRegion": "eu-west-1", "ec2:InstanceType": "m5.24xlarge"}),
        ("create an IAM role (global, us-east-1)", "iam:CreateRole", "*", "admin", {"aws:RequestedRegion": "us-east-1"}),
        ("list buckets as the root user", "s3:ListAllMyBuckets", "*", "root", {"aws:RequestedRegion": "eu-west-1"}),
    ]
    rows = []
    for name, action, res, who, ctx in reqs:
        row = {"request": name, "results": {}}
        for acct, ou in cols:
            aid = "999900000001"
            arn = "arn:aws:iam::%s:root" % aid if who == "root" else ROLE % (aid, who)
            p = {"type": "user" if who == "root" else "role_session", "account": aid,
                 "arn": arn if who == "root" else "arn:aws:sts::%s:assumed-role/%s/s" % (aid, who), "role_arn": None if who == "root" else arn}
            req = {"principal": p, "action": action, "resource": res, "identity": [d3.FULL],
                   "scps": scps_for(ou) if ou else [], "context": dict(ctx, **{"aws:PrincipalArn": arn})}
            row["results"][acct] = d3.evaluate(req)[0]
        rows.append(row)
    # the RCP: a bucket in the log archive account whose policy (wrongly, in one case) allows an outside account
    rcp = [[d3.FULL] + [pols[n]["doc"] for t, n in rcp_at if t == "root"]]
    bucket = "arn:aws:s3:::lab-org-trail-log-archive/x"
    org_id = "o-lab0example"

    def rcp_case(name, principal, ctx, bucket_principal, rcps):
        bp = d3.pol(d3.st("Allow", "s3:GetObject", bucket, Principal=bucket_principal))
        req = {"principal": principal, "action": "s3:GetObject", "resource": bucket, "identity": [d3.FULL],
               "resource_policy": bp, "resource_account": "999900000002", "rcps": rcps, "context": ctx}
        return {"case": name, "decision": d3.evaluate(req)[0]}
    inside = {"type": "role_session", "account": "999900000001", "arn": "arn:aws:sts::999900000001:assumed-role/app/s",
              "role_arn": ROLE % ("999900000001", "app")}
    outside = {"type": "role_session", "account": "111100009999", "arn": "arn:aws:sts::111100009999:assumed-role/x/s",
               "role_arn": ROLE % ("111100009999", "x")}
    svc = {"type": "service", "account": "aws-service", "service": "cloudtrail.amazonaws.com", "arn": None, "role_arn": None}
    rc = [
        rcp_case("a role in another account of the organization", inside,
                 {"aws:PrincipalOrgID": org_id, "aws:PrincipalIsAWSService": "false"}, {"AWS": inside["role_arn"]}, rcp),
        rcp_case("an outside account the bucket policy allows", outside,
                 {"aws:PrincipalOrgID": "o-other", "aws:PrincipalIsAWSService": "false"}, {"AWS": outside["role_arn"]}, rcp),
        rcp_case("the same outside account, RCP not attached", outside,
                 {"aws:PrincipalOrgID": "o-other", "aws:PrincipalIsAWSService": "false"}, {"AWS": outside["role_arn"]}, [[d3.FULL]]),
        rcp_case("CloudTrail's service principal (its side modelled as allowed)", svc,
                 {"aws:PrincipalIsAWSService": "true"}, {"Service": "cloudtrail.amazonaws.com"}, rcp),
    ]
    print(json.dumps({"columns": [c for c, _ in cols], "rows": rows, "rcp": rc}))


if __name__ == "__main__":
    c, a = sys.argv[1], sys.argv[2:]
    {"plan": cmd_plan, "guardrails": cmd_guardrails}[c](*a)
