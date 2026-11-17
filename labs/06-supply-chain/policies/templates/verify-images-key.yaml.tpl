# Key-based image verification for the local lab. run-static.sh and setup.sh render this
# template with the lab's public key and registry prefix, writing out/verify-images-key.yaml.
# The rendered file contains a generated key, so it lives in out/ and is never committed.
apiVersion: policies.kyverno.io/v1
kind: ImageValidatingPolicy
metadata:
  name: verify-cart-key
spec:
  validationActions: [Deny]
  matchConstraints:
    resourceRules:
      - apiGroups: [""]
        apiVersions: [v1]
        operations: [CREATE, UPDATE]
        resources: [pods]
  matchImageReferences:
    - glob: "@@REGISTRY@@/shop/*"
  attestors:
    - name: labkey
      cosign:
        key:
          data: |
@@PUBKEY@@
        # The lab signs without a transparency log (see signing/no-tlog-signing-config.json),
        # so verification must not require one. Never set this in production.
        ctlog:
          insecureIgnoreTlog: true
  attestations:
    - name: sbom
      intoto:
        type: https://cyclonedx.org/bom
  validations:
    - expression: >-
        images.containers.map(image, verifyImageSignatures(image, [attestors.labkey])).all(e, e > 0)
      message: Image must be signed by the shop release key.
    - expression: >-
        images.containers.map(image, verifyAttestationSignatures(image, attestations.sbom, [attestors.labkey])).all(e, e > 0)
      message: Image must carry a signed CycloneDX SBOM attestation.
