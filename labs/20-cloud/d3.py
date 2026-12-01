"""D3 lab helper (Python standard library only).

  d3.py cases
      run an evaluator of AWS's DOCUMENTED policy evaluation logic (IAM User Guide, "How AWS enforcement code logic
      evaluates requests", "Cross-account policy evaluation logic", permissions boundaries, session policies; AWS
      Organizations "SCP evaluation"; condition operators) against cases whose outcome AWS's documentation states.
      This is a model written from the documentation, not AWS's code: agreeing with the stated outcomes shows the
      model is faithful on those cases, nothing more.
  d3.py plan PLAN_JSON
      from `terraform show -json`: resources to create, the policy documents they carry, and whether the GitHub
      trust policy has the subject condition IAM requires when the policy is created
  d3.py oidc PLAN_JSON OUTDIR
      an OIDC analogue: an RSA key and JWKS made here, GitHub-style ID tokens signed RS256 (pure Python), verified the
      way AWS's documentation describes AssumeRoleWithWebIdentity (signature against the JWKS, then the role's trust
      policy), with the trust policy taken from the plan. Writes one token's signing input, signature and public key
      for an independent check with openssl.
  d3.py vendor PLAN_JSON
      the third-party role's trust policy from the plan, evaluated for the documented confused-deputy scenario
"""
import base64, hashlib, json, random, re, sys, time

MUT = set()   # deliberately wrong variants of the logic, to show the cases can tell them apart

# ---------------------------------------------------------------- the evaluator (documented logic only)


def as_list(x):
    return x if isinstance(x, list) else [x]


def wild(pattern, value, ci=False):
    # IAM wildcards: * any run of characters, ? one character
    rx = "^" + "".join(".*" if c == "*" else "." if c == "?" else re.escape(c) for c in pattern) + "$"
    return re.match(rx, value, re.I if ci else 0) is not None


OPS = {
    "StringEquals": lambda v, p: v == p,
    "StringLike": lambda v, p: wild(p, v),
    "ArnEquals": lambda v, p: v == p,
    "ArnLike": lambda v, p: wild(p, v),
    "Bool": lambda v, p: str(v).lower() == str(p).lower(),
}
NEGATED = {"StringNotEquals": "StringEquals", "StringNotLike": "StringLike", "ArnNotEquals": "ArnEquals",
           "ArnNotLike": "ArnLike"}


def cond_ok(cond, ctx):
    # operators AND; keys within an operator AND; values for one key OR (negated operators: NOR)
    for op, kv in (cond or {}).items():
        base, ifexists = (op[:-8], True) if op.endswith("IfExists") else (op, False)
        for key, vals in kv.items():
            vals = as_list(vals)
            if base == "Null":   # true when the key is absent, as the value says
                if (key not in ctx) != (str(vals[0]).lower() == "true"):
                    return False
                continue
            if key not in ctx:
                if ifexists:
                    continue
                if base in NEGATED and "negated-missing-false" not in MUT:   # documented: a negated operator with the key absent is true
                    continue
                return False          # documented: otherwise the values do not match, the condition is false
            got = as_list(ctx[key])
            if base in NEGATED:
                f = OPS[NEGATED[base]]
                if any(f(g, p) for g in got for p in vals):
                    return False
            else:
                f = OPS[base]
                if not any(f(g, p) for g in got for p in vals):
                    return False
    return True


def principal_ok(stmt, req):
    if "Principal" not in stmt:
        return True   # identity-based policies, SCPs, boundaries, session policies name no principal
    pr = stmt["Principal"]
    if pr == "*":
        return True
    p = req["principal"]
    for kind, ids in pr.items():
        for i in as_list(ids):
            if kind == "AWS":
                if i == "*" or i in (p.get("arn"), p.get("role_arn"), p.get("user_arn")):
                    return True
                m = re.match(r"^arn:aws:iam::(\d{12}):root$", i) or re.match(r"^(\d{12})$", i)
                if m and m.group(1) == p.get("account"):
                    return True
            elif kind == "Federated" and i == p.get("federated"):
                return True
            elif kind == "Service" and i == p.get("service"):
                return True
    return False


def stmt_matches(stmt, req):
    acts = stmt.get("Action"); nacts = stmt.get("NotAction")
    if acts is not None and not any(wild(a, req["action"], ci=True) for a in as_list(acts)):
        return False
    if nacts is not None and any(wild(a, req["action"], ci=True) for a in as_list(nacts)):
        return False
    res = stmt.get("Resource"); nres = stmt.get("NotResource")
    if res is not None and not any(wild(r, req["resource"]) for r in as_list(res)):
        return False
    if nres is not None and any(wild(r, req["resource"]) for r in as_list(nres)):
        return False
    return principal_ok(stmt, req) and cond_ok(stmt.get("Condition"), req.get("context", {}))


def matching(policies, req, effect):
    return [s for pol in policies for s in as_list(pol["Statement"]) if s["Effect"] == effect and stmt_matches(s, req)]


def resource_grant(policy, req):
    """Which principal form an Allow in a resource-based policy names: 'session', 'user', 'role', 'account' or None."""
    if not policy:
        return None
    p = req["principal"]; kinds = []
    for s in as_list(policy["Statement"]):
        if s["Effect"] != "Allow" or not stmt_matches(s, req):
            continue
        ids = [i for v in s["Principal"].values() for i in as_list(v)] if isinstance(s.get("Principal"), dict) else ["*"]
        if p.get("arn") in ids and p["type"] in ("role_session", "federated_user", "web_identity"):
            kinds.append("session")
        elif p.get("arn") in ids and p["type"] == "user":
            kinds.append("user")
        elif p.get("role_arn") in ids:
            kinds.append("role")
        else:
            kinds.append("account")
    for k in ("session", "user", "role", "account"):
        if k in kinds:
            return k
    return None


def evaluate(req):
    """Return (decision, reason). req: principal, action, resource, context, and the policies that apply:
    identity, boundary, session, resource, scps (list of levels, root first), rcps (levels), resource_account."""
    p = req["principal"]
    same = req.get("resource_account", p["account"]) == p["account"]
    if same:
        return evaluate_account(req, side="both")
    if "one-sided-cross-account" in MUT:
        return evaluate_account(req, side="resource")
    a = evaluate_account(req, side="principal")
    b = evaluate_account(req, side="resource")
    if a[0] == "Allow" and b[0] == "Allow":
        return "Allow", "both accounts allow"
    return "Deny", "principal's account: %s; resource's account: %s" % (a[1], b[1])


def evaluate_account(req, side):
    p = req["principal"]
    ident = req.get("identity", []) if side in ("both", "principal") else []
    bnd = [req["boundary"]] if req.get("boundary") and side in ("both", "principal") else []
    sess = [req["session"]] if req.get("session") and side in ("both", "principal") else []
    scps = req.get("scps", []) if side in ("both", "principal") else []
    rcps = req.get("rcps", []) if side in ("both", "resource") else []
    res = req.get("resource_policy") if side in ("both", "resource") else None
    # 1. explicit deny anywhere that applies
    every = ident + bnd + sess + [pol for lvl in scps + rcps for pol in lvl] + ([res] if res else [])
    if matching(every, req, "Deny") and not ("allow-overrides-deny" in MUT and matching(ident + ([res] if res else []), req, "Allow")):
        return "Deny", "explicit deny"
    # 2. RCPs: RCPFullAWSAccess is always attached and cannot be detached, so they act through Deny only (step 1)
    # 3. SCPs: an Allow at every level from the root to the account
    if "scp-any-level" in MUT:
        if scps and not any(matching(lvl, req, "Allow") for lvl in scps):
            return "Deny", "no SCP allow"
    else:
        for i, lvl in enumerate(scps):
            if not matching(lvl, req, "Allow"):
                return "Deny", "no SCP allow at level %d" % i
    grant = resource_grant(res, req)
    if side == "resource":
        return ("Allow", "resource policy allows") if grant else ("Deny", "resource policy does not allow (implicit)")
    if req.get("trust_only"):   # AssumeRoleWithWebIdentity: no AWS identity; only the role's trust policy decides
        return ("Allow", "trust policy allows") if grant else ("Deny", "trust policy does not allow (implicit)")
    # 4. resource-based policy naming the user or the session directly: not limited by implicit denies below
    if side == "both" and grant in ("session", "user"):
        return "Allow", "resource policy grants the %s directly" % grant
    role_grant = side == "both" and grant == "role"
    # 5. identity-based policies (a resource policy naming the role ARN stands in for them)
    if not role_grant and not matching(ident, req, "Allow") and not ("scp-grants" in MUT and scps):
        return "Deny", "no identity-based allow (implicit)"
    # 6. permissions boundary
    if bnd and "boundary-ignored" not in MUT and not matching(bnd, req, "Allow"):
        return "Deny", "boundary does not allow (implicit)"
    # 7. session policy
    if sess and "session-ignored" not in MUT and not matching(sess, req, "Allow"):
        return "Deny", "session policy does not allow (implicit)"
    return "Allow", "allowed"


def pol(*stmts):
    return {"Version": "2012-10-17", "Statement": list(stmts)}


def st(effect, action, resource="*", **kw):
    s = {"Effect": effect, "Action": action, "Resource": resource}
    s.update(kw)
    return s


FULL = pol(st("Allow", "*"))

# ---------------------------------------------------------------- cases with outcomes stated in AWS's documentation
# Names and ARNs are the lab's own; the shapes follow the documented examples.


def cases():
    A, B = "111111111111", "222222222222"
    user = {"type": "user", "arn": "arn:aws:iam::%s:user/carlos" % A, "account": A}
    carlos_id = pol(st("Allow", ["s3:GetBucketLocation", "s3:ListAllMyBuckets"], "arn:aws:s3:::*"),
                    st("Allow", "s3:*", ["arn:aws:s3:::carlos-bucket", "arn:aws:s3:::carlos-bucket/*"]),
                    st("Deny", "s3:*", ["arn:aws:s3:::*log*", "arn:aws:s3:::*log*/*"]))
    carlos_bucket = pol(st("Allow", "s3:*", ["arn:aws:s3:::carlos-bucket", "arn:aws:s3:::carlos-bucket/*"],
                           Principal={"AWS": user["arn"]}))
    demo = {"type": "role_session", "arn": "arn:aws:sts::%s:assumed-role/Demo/carlos" % A,
            "role_arn": "arn:aws:iam::%s:role/Demo" % A, "account": A}
    demo_id = pol(st("Allow", "s3:ListAllMyBuckets"), st("Allow", "s3:*Object*", "arn:aws:s3:::prod-bucket/*"),
                  st("Deny", "s3:*", ["arn:aws:s3:::*log*", "arn:aws:s3:::*log*/*"]))
    prod_bucket = pol(st("Allow", ["s3:GetObject*", "s3:PutObject*", "s3:ReplicateObject", "s3:RestoreObject"],
                         "arn:aws:s3:::prod-bucket/*", Principal={"AWS": demo["role_arn"]}))
    shirley = {"type": "user", "arn": "arn:aws:iam::%s:user/shirley" % A, "account": A}
    bnd = pol(st("Allow", ["s3:*", "cloudwatch:*", "ec2:*"]))
    sess = {"type": "role_session", "arn": "arn:aws:sts::%s:assumed-role/app/s1" % A,
            "role_arn": "arn:aws:iam::%s:role/app" % A, "account": A}
    vendor = {"type": "role_session", "arn": "arn:aws:sts::444455556666:assumed-role/exampleCorp/job", "account": "444455556666",
              "role_arn": "arn:aws:iam::444455556666:role/exampleCorp"}
    trust = pol(st("Allow", "sts:AssumeRole", "arn:aws:iam::%s:role/ExampleRole" % A,
                   Principal={"AWS": "arn:aws:iam::444455556666:root"}, Condition={"StringEquals": {"sts:ExternalId": "12345"}}))
    vendor_id = pol(st("Allow", "sts:AssumeRole"))
    put = lambda b, k="f": "arn:aws:s3:::%s/%s" % (b, k)
    C = []

    def case(cid, src, expect, **req):
        C.append((cid, src, expect, req))

    case("single-explicit-deny", "IAM single-account example: identity policy denies *log* buckets", "Deny",
         principal=user, action="s3:PutObject", resource=put("carlos-bucket-logs"), identity=[carlos_id])
    case("single-both-allow", "same example, own bucket: identity and bucket policy both allow", "Allow",
         principal=user, action="s3:PutObject", resource=put("carlos-bucket"), identity=[carlos_id], resource_policy=carlos_bucket)
    case("single-resource-only", "same account: either the identity or the resource policy allowing is enough", "Allow",
         principal=user, action="s3:PutObject", resource=put("carlos-bucket"), identity=[], resource_policy=carlos_bucket)
    case("cross-explicit-deny", "IAM cross-account example: Demo role, *log* bucket", "Deny",
         principal=demo, action="s3:PutObject", resource=put("prod-bucket-logs"), identity=[demo_id], resource_account=B)
    case("cross-both-allow", "same example, production bucket: both accounts allow", "Allow",
         principal=demo, action="s3:PutObject", resource=put("prod-bucket"), identity=[demo_id], resource_policy=prod_bucket, resource_account=B)
    case("cross-delete", "same example: the bucket policy lets the role create and edit, not delete", "Deny",
         principal=demo, action="s3:DeleteObject", resource=put("prod-bucket"), identity=[demo_id], resource_policy=prod_bucket, resource_account=B)
    case("cross-no-identity", "cross-account: the principal's identity policy must also allow", "Deny",
         principal=demo, action="s3:PutObject", resource=put("prod-bucket"), identity=[], resource_policy=prod_bucket, resource_account=B)
    case("scp-missing-at-ou", "SCP evaluation: an Allow is needed at every level; missing at the OU", "Deny",
         principal=user, action="s3:PutObject", resource=put("carlos-bucket"), identity=[carlos_id], scps=[[FULL], [], [FULL]])
    case("scp-deny-at-ou", "SCP evaluation: a Deny at any level denies", "Deny",
         principal=user, action="s3:PutObject", resource=put("carlos-bucket"), identity=[carlos_id],
         scps=[[FULL], [FULL, pol(st("Deny", "s3:*"))], [FULL]])
    case("scp-allows-all", "FullAWSAccess at every level and an identity allow", "Allow",
         principal=user, action="s3:PutObject", resource=put("carlos-bucket"), identity=[carlos_id], scps=[[FULL], [FULL], [FULL]])
    case("scp-no-iam-policy", "SCPs never grant: a user without IAM policies has no access", "Deny",
         principal=user, action="s3:PutObject", resource=put("carlos-bucket"), identity=[], scps=[[FULL], [FULL]])
    case("boundary-caps", "permissions boundary example: boundary allows S3, CloudWatch, EC2; iam:CreateUser fails", "Deny",
         principal=shirley, action="iam:CreateUser", resource="*", identity=[pol(st("Allow", "iam:CreateUser"))], boundary=bnd)
    case("boundary-intersection", "boundary and identity both allow S3", "Allow",
         principal=shirley, action="s3:GetObject", resource=put("x"), identity=[pol(st("Allow", "s3:*"))], boundary=bnd)
    case("boundary-not-a-grant", "a boundary does not grant on its own", "Deny",
         principal=shirley, action="s3:GetObject", resource=put("x"), identity=[], boundary=bnd)
    rp_user = pol(st("Allow", "sqs:SendMessage", "arn:aws:sqs:eu-west-1:%s:q" % A, Principal={"AWS": shirley["arn"]}))
    case("rbp-user-arn", "same account: a resource policy naming the user ARN is not limited by the boundary", "Allow",
         principal=shirley, action="sqs:SendMessage", resource="arn:aws:sqs:eu-west-1:%s:q" % A, identity=[], boundary=bnd, resource_policy=rp_user)
    rp_role = pol(st("Allow", "sqs:SendMessage", "arn:aws:sqs:eu-west-1:%s:q" % A, Principal={"AWS": sess["role_arn"]}))
    case("rbp-role-arn", "same account: a resource policy naming the role ARN is limited by the session's boundary", "Deny",
         principal=sess, action="sqs:SendMessage", resource="arn:aws:sqs:eu-west-1:%s:q" % A, identity=[], boundary=bnd, resource_policy=rp_role)
    case("rbp-role-arn-no-boundary", "same, no boundary: the resource policy naming the role is enough", "Allow",
         principal=sess, action="sqs:SendMessage", resource="arn:aws:sqs:eu-west-1:%s:q" % A, identity=[], resource_policy=rp_role)
    rp_sess = pol(st("Allow", "sqs:SendMessage", "arn:aws:sqs:eu-west-1:%s:q" % A, Principal={"AWS": sess["arn"]}))
    case("rbp-session-arn", "same account: a resource policy naming the role session is not limited by the boundary", "Allow",
         principal=sess, action="sqs:SendMessage", resource="arn:aws:sqs:eu-west-1:%s:q" % A, identity=[], boundary=bnd, resource_policy=rp_sess)
    case("session-policy-narrows", "session policy: the session gets the intersection; PutObject not in it", "Deny",
         principal=sess, action="s3:PutObject", resource=put("x"), identity=[pol(st("Allow", "s3:*"))], session=pol(st("Allow", "s3:GetObject")))
    case("session-policy-allows", "session policy: GetObject is in both", "Allow",
         principal=sess, action="s3:GetObject", resource=put("x"), identity=[pol(st("Allow", "s3:*"))], session=pol(st("Allow", "s3:GetObject")))
    role_arn = "arn:aws:iam::%s:role/ExampleRole" % A
    for cid, ext, exp in (("external-id-right", "12345", "Allow"), ("external-id-other-customer", "67890", "Deny"),
                          ("external-id-missing", None, "Deny")):
        case(cid, "confused deputy: the trust policy requires the external ID Example Corp issued to this customer", exp,
             principal=vendor, action="sts:AssumeRole", resource=role_arn, identity=[vendor_id], resource_policy=trust,
             resource_account=A, context={} if ext is None else {"sts:ExternalId": ext})
    perimeter = pol(st("Deny", "s3:*", Condition={"StringNotEquals": {"aws:PrincipalOrgID": "o-lab"}}))
    case("negated-missing-key", "condition operators: a negated operator with the key absent is true, so the Deny applies", "Deny",
         principal=user, action="s3:GetObject", resource=put("carlos-bucket"), identity=[carlos_id, perimeter], context={})
    case("negated-key-present", "same Deny, key present and matching the organization: condition false", "Allow",
         principal=user, action="s3:GetObject", resource=put("carlos-bucket"), identity=[carlos_id, perimeter], context={"aws:PrincipalOrgID": "o-lab"})
    regions = pol(st("Allow", "ec2:*", Condition={"StringEquals": {"aws:RequestedRegion": ["eu-west-1", "eu-central-1"]}}))
    case("values-or", "multiple values for one key are ORed", "Allow",
         principal=user, action="ec2:RunInstances", resource="*", identity=[regions], context={"aws:RequestedRegion": "eu-central-1"})
    case("missing-key-false", "a non-negated operator with the key absent is false", "Deny",
         principal=user, action="ec2:RunInstances", resource="*", identity=[regions], context={})
    return C


MUTANTS = ("allow-overrides-deny", "scp-any-level", "scp-grants", "boundary-ignored", "session-ignored",
           "negated-missing-false", "one-sided-cross-account")


def cmd_cases():
    out = []
    for cid, src, exp, req in cases():
        got, why = evaluate(req)
        out.append({"id": cid, "source": src, "expected": exp, "got": got, "reason": why, "match": got == exp})
    killed = {}
    for m in MUTANTS:   # each wrong variant must disagree with at least one documented outcome
        MUT.clear(); MUT.add(m)
        killed[m] = [cid for cid, src, exp, req in cases() if evaluate(req)[0] != exp]
    MUT.clear()
    print(json.dumps({"cases": out, "total": len(out), "matching": sum(c["match"] for c in out), "mutants": killed}))


# ---------------------------------------------------------------- the plan


def plan_policies(path):
    p = json.load(open(path))
    rcs = [rc for rc in p.get("resource_changes", []) if "create" in rc["change"]["actions"]]
    docs = {}
    for rc in rcs:
        a = rc["change"]["after"]
        for k in ("assume_role_policy", "policy", "content"):
            if isinstance(a.get(k), str) and a[k].strip().startswith("{"):
                docs[rc["address"]] = json.loads(a[k])
    return rcs, docs


def gh_sub_problem(trust):
    # IAM's create-time check for GitHub's OIDC provider: the :sub condition key present, not solely wildcards or null
    vals = []
    for s in as_list(trust["Statement"]):
        for op, kv in s.get("Condition", {}).items():
            vals += as_list(kv.get("token.actions.githubusercontent.com:sub", []))
    if not vals:
        return "no token.actions.githubusercontent.com:sub condition"
    if all(re.fullmatch(r"[*?]+", v or "") for v in vals):
        return "subject condition is only wildcards"
    return None


def cmd_plan(path):
    rcs, docs = plan_policies(path)
    from collections import Counter
    trust = docs.get("aws_iam_role.ci")
    print(json.dumps({"creates": dict(sorted(Counter(rc["type"] for rc in rcs).items())), "total": len(rcs),
                      "policies": sorted(docs), "gh_subjects": [v for s in as_list(trust["Statement"]) for kv in s.get("Condition", {}).values()
                                                               for v in as_list(kv.get("token.actions.githubusercontent.com:sub", []))],
                      "gh_sub_problem": gh_sub_problem(trust)}))


# ---------------------------------------------------------------- OIDC analogue: RSA, RS256, JWKS, verification

def b64u(b):
    return base64.urlsafe_b64encode(b).rstrip(b"=").decode()


def ub64u(s):
    return base64.urlsafe_b64decode(s + "=" * (-len(s) % 4))


def is_prime(n, rnd):
    if n < 2:
        return False
    for q in (2, 3, 5, 7, 11, 13, 17, 19, 23, 29, 31, 37):
        if n % q == 0:
            return n == q
    d, r = n - 1, 0
    while d % 2 == 0:
        d //= 2; r += 1
    for _ in range(40):
        a = rnd.randrange(2, n - 1); x = pow(a, d, n)
        if x in (1, n - 1):
            continue
        for _ in range(r - 1):
            x = pow(x, 2, n)
            if x == n - 1:
                break
        else:
            return False
    return True


def keygen(bits=2048, seed=3):
    rnd = random.Random(seed); e = 65537
    while True:
        ps = []
        while len(ps) < 2:
            c = rnd.getrandbits(bits // 2) | (1 << (bits // 2 - 1)) | (1 << (bits // 2 - 2)) | 1
            if is_prime(c, rnd) and (c - 1) % e:
                ps.append(c)
        p, q = ps; n = p * q
        if n.bit_length() == bits and p != q:
            return n, e, pow(e, -1, (p - 1) * (q - 1))


DIGESTINFO = bytes.fromhex("3031300d060960864801650304020105000420")   # SHA-256, PKCS #1 v1.5 (RFC 8017)


def emsa(msg, k):
    t = DIGESTINFO + hashlib.sha256(msg).digest()
    return b"\x00\x01" + b"\xff" * (k - len(t) - 3) + b"\x00" + t


def sign(msg, n, d):
    k = (n.bit_length() + 7) // 8
    return pow(int.from_bytes(emsa(msg, k), "big"), d, n).to_bytes(k, "big")


def verify(msg, sig, n, e):
    k = (n.bit_length() + 7) // 8
    return len(sig) == k and pow(int.from_bytes(sig, "big"), e, n).to_bytes(k, "big") == emsa(msg, k)


def der_len(n):
    if n < 128:
        return bytes([n])
    b = n.to_bytes((n.bit_length() + 7) // 8, "big")
    return bytes([0x80 | len(b)]) + b


def der(tag, body):
    return bytes([tag]) + der_len(len(body)) + body


def der_int(i):
    b = i.to_bytes((i.bit_length() + 7) // 8 or 1, "big")
    return der(0x02, (b"\x00" + b) if b[0] & 0x80 else b)


def spki_pem(n, e):
    alg = der(0x30, bytes.fromhex("06092a864886f70d0101010500"))   # rsaEncryption, NULL
    body = der(0x30, alg + der(0x03, b"\x00" + der(0x30, der_int(n) + der_int(e))))
    s = base64.b64encode(body).decode()
    return "-----BEGIN PUBLIC KEY-----\n" + "\n".join(s[i:i + 64] for i in range(0, len(s), 64)) + "\n-----END PUBLIC KEY-----\n"


ISS = "https://token.actions.githubusercontent.com"


def mint(claims, n, d, kid):
    h = b64u(json.dumps({"alg": "RS256", "typ": "JWT", "kid": kid}, separators=(",", ":")).encode())
    c = b64u(json.dumps(claims, separators=(",", ":")).encode())
    return h + "." + c + "." + b64u(sign((h + "." + c).encode(), n, d))


def sts_like(token, jwks, client_ids, trust, role_arn, now):
    """What AWS documents for AssumeRoleWithWebIdentity: verify the signature with the IdP's JWKS; then the token
    must be valid (issuer, audience registered on the provider, not expired) and the trust policy's conditions met."""
    try:
        h, c, s = token.split(".")
        hdr = json.loads(ub64u(h)); claims = json.loads(ub64u(c))
    except Exception:
        return "rejected", "malformed token"
    key = next((k for k in jwks["keys"] if k["kid"] == hdr.get("kid")), None)
    if hdr.get("alg") != "RS256" or not key:
        return "rejected", "unknown key or algorithm"
    n, e = int.from_bytes(ub64u(key["n"]), "big"), int.from_bytes(ub64u(key["e"]), "big")
    if not verify((h + "." + c).encode(), ub64u(s), n, e):
        return "rejected", "signature does not verify against the JWKS"
    if claims.get("iss") != ISS:
        return "rejected", "issuer is not the provider's"
    if claims.get("aud") not in client_ids:
        return "rejected", "audience not registered on the provider"
    if claims.get("exp", 0) <= now:
        return "rejected", "token expired"
    host = ISS.split("://", 1)[1]
    req = {"principal": {"type": "web_identity", "arn": None, "account": None, "federated": "arn:aws:iam::111122223333:oidc-provider/" + host},
           "action": "sts:AssumeRoleWithWebIdentity", "resource": role_arn, "resource_policy": trust, "trust_only": True,
           "context": {host + ":sub": claims["sub"], host + ":aud": claims["aud"]}}
    d, why = evaluate_account(req, side="both")
    return ("credentials" if d == "Allow" else "denied"), why


def cmd_oidc(path, outdir):
    _, docs = plan_policies(path)
    trust = docs["aws_iam_role.ci"]
    t0 = time.time(); n, e, d = keygen(); kt = round(time.time() - t0, 1)
    kid = "lab-1"
    jwks = {"keys": [{"kty": "RSA", "alg": "RS256", "use": "sig", "kid": kid, "n": b64u(n.to_bytes((n.bit_length() + 7) // 8, "big")), "e": b64u(e.to_bytes(3, "big"))}]}
    now = 2000000000   # a fixed clock, so tokens and results are the same every run
    base = {"iss": ISS, "aud": "sts.amazonaws.com", "iat": now - 60, "nbf": now - 60, "exp": now + 300}
    subs = [("push to main", "repo:octo-org/octo-repo:ref:refs/heads/main"),
            ("pull request", "repo:octo-org/octo-repo:pull_request"),
            ("main, job with environment production", "repo:octo-org/octo-repo:environment:production"),
            ("another repository in the organization", "repo:octo-org/other-repo:ref:refs/heads/main"),
            ("another organization", "repo:evil-org/octo-repo:ref:refs/heads/main")]
    results = []
    for name, sub in subs:
        tok = mint(dict(base, sub=sub), n, d, kid)
        results.append({"token": name, "sub": sub, **dict(zip(("outcome", "why"), sts_like(tok, jwks, ["sts.amazonaws.com"], trust, "arn:aws:iam::111122223333:role/ci-deploy", now)))})
    pr = mint(dict(base, sub=subs[1][1]), n, d, kid)
    h, c, s = pr.split(".")
    forged = h + "." + b64u(json.dumps(dict(base, sub=subs[0][1]), separators=(",", ":")).encode()) + "." + s
    bad = [("pull-request token with its subject edited to main", forged),
           ("audience https://github.com/octo-org", mint(dict(base, sub=subs[0][1], aud="https://github.com/octo-org"), n, d, kid)),
           ("expired 10 s ago", mint(dict(base, sub=subs[0][1], exp=now - 10), n, d, kid))]
    for name, tok in bad:
        results.append({"token": name, **dict(zip(("outcome", "why"), sts_like(tok, jwks, ["sts.amazonaws.com"], trust, "arn:aws:iam::111122223333:role/ci-deploy", now)))})
    # files for an independent signature check with openssl
    good = mint(dict(base, sub=subs[0][1]), n, d, kid); h, c, s = good.split(".")
    open(outdir + "/signing-input.txt", "wb").write((h + "." + c).encode())
    open(outdir + "/signature.bin", "wb").write(ub64u(s))
    # the forged token: the pull-request token's header and signature around main's claims; check that signature
    open(outdir + "/forged-input.txt", "wb").write(forged.rsplit(".", 1)[0].encode())
    open(outdir + "/forged-signature.bin", "wb").write(ub64u(forged.rsplit(".", 1)[1]))
    open(outdir + "/pr-input.txt", "wb").write(pr.rsplit(".", 1)[0].encode())
    open(outdir + "/public.pem", "w", newline="\n").write(spki_pem(n, e))
    open(outdir + "/jwks.json", "w").write(json.dumps(jwks))
    print(json.dumps({"key_bits": n.bit_length(), "keygen_s": kt, "subjects": gh_subjects(trust), "results": results}))


def gh_subjects(trust):
    return [v for s in as_list(trust["Statement"]) for kv in s.get("Condition", {}).values()
            for v in as_list(kv.get("token.actions.githubusercontent.com:sub", []))]


def cmd_vendor(path):
    _, docs = plan_policies(path)
    trust = docs["aws_iam_role.vendor"]
    corp = {"type": "role_session", "arn": "arn:aws:sts::444455556666:assumed-role/exampleCorp/job", "account": "444455556666",
            "role_arn": "arn:aws:iam::444455556666:role/exampleCorp"}
    other = {"type": "role_session", "arn": "arn:aws:sts::777788889999:assumed-role/someone/job", "account": "777788889999",
             "role_arn": "arn:aws:iam::777788889999:role/someone"}
    out = []
    for name, who, ctx in (("the vendor, with this customer's external ID 12345", corp, {"sts:ExternalId": "12345"}),
                           ("the vendor, acting for another customer (external ID 67890)", corp, {"sts:ExternalId": "67890"}),
                           ("the vendor, no external ID", corp, {}),
                           ("another account, with the right external ID", other, {"sts:ExternalId": "12345"})):
        dcs, why = evaluate({"principal": who, "action": "sts:AssumeRole", "resource": "arn:aws:iam::111122223333:role/vendor-cost-reader",
                             "identity": [pol(st("Allow", "sts:AssumeRole"))], "resource_policy": trust,
                             "resource_account": "111122223333", "context": ctx})
        out.append({"caller": name, "decision": dcs, "why": why})
    print(json.dumps({"results": out}))


if __name__ == "__main__":
    c, a = sys.argv[1], sys.argv[2:]
    {"cases": cmd_cases, "plan": cmd_plan, "oidc": cmd_oidc, "vendor": cmd_vendor}[c](*a)
