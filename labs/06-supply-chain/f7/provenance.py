"""Take apart npm's attestations for one package version and check them against the tarball.

Usage: provenance.py <attestations.json> <package.tgz> <out-dir>
Prints each attestation's type and signing material, the in-toto statement, whether the subject digest
matches the tarball, and the SLSA predicate's claims. Writes bundle-slsa.json, cert-slsa.der and
commit.txt (the source commit from the provenance) to <out-dir> for the Cosign and openssl steps.
"""
import base64, hashlib, json, sys

att_path, tgz_path, out = sys.argv[1:]
tgz = open(tgz_path, "rb").read()
digest = hashlib.sha512(tgz).hexdigest()
for a in json.load(open(att_path, encoding="utf-8"))["attestations"]:
    b = a["bundle"]
    vm = b["verificationMaterial"]
    st = json.loads(base64.b64decode(b["dsseEnvelope"]["payload"]))
    signed_with = "certificate (keyless)" if "certificate" in vm else "public key " + vm["publicKey"]["hint"][:12]
    print(f"{a['predicateType']}")
    print(f"  bundle {b['mediaType'].split('/')[-1]}, signed with {signed_with}, statement {st['_type']}")
    subj = st["subject"][0]
    print(f"  subject {subj['name']} sha512 {subj['digest']['sha512'][:16]}...; subject digest matches the tarball: {subj['digest']['sha512'] == digest}")
    if a["predicateType"] == "https://slsa.dev/provenance/v1":
        p = st["predicate"]
        bd, rd = p["buildDefinition"], p["runDetails"]
        wf = bd["externalParameters"]["workflow"]
        dep = bd["resolvedDependencies"][0]
        print(f"  buildType           {bd['buildType']}")
        print(f"  workflow            {wf['repository']} {wf['path']} @ {wf['ref']}")
        print(f"  trigger             {bd['internalParameters']['github']['event_name']}")
        print(f"  source              {dep['uri']} commit {dep['digest']['gitCommit']}")
        print(f"  builder.id          {rd['builder']['id']}")
        print(f"  invocationId        {rd['metadata']['invocationId']}")
        json.dump(b, open(f"{out}/bundle-slsa.json", "w", encoding="utf-8"))
        open(f"{out}/cert-slsa.der", "wb").write(base64.b64decode(vm["certificate"]["rawBytes"]))
        open(f"{out}/commit.txt", "w").write(dep["digest"]["gitCommit"])
