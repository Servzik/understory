# The same bucket with the real problems fixed and the two checks this team has decided do not
# apply skipped inline, each with a reason. Checkov records skips in its report, so they are
# reviewable rather than invisible.

resource "aws_s3_bucket" "artifacts" {
  #checkov:skip=CKV_AWS_144:Build artefacts are reproducible from source; cross-region replication is not worth the cost (ADR-0042)
  #checkov:skip=CKV2_AWS_62:No consumer for bucket events; revisit if we add event-driven processing
  bucket = "shop-build-artifacts"
}
