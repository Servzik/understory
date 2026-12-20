#!/bin/sh
# D8 lab, sections 2 and 3 (run by run-d8.sh in the amazon/aws-cli image against LocalStack's S3 emulation). An
# analogue: LocalStack implements the S3 API, not S3's storage; what carries over is the API's documented semantics
# (versions, delete markers, conditional writes, Object Lock). Every line of output starts with a tag for run-d8.sh.
E="--endpoint-url http://d8-s3:4566"
s3() { aws $E s3api "$@"; }
s3 create-bucket --bucket lab --create-bucket-configuration LocationConstraint=eu-west-1 >/dev/null
s3 put-bucket-versioning --bucket lab --versioning-configuration Status=Enabled

# versions and delete markers
printf one > /tmp/f; v1=$(s3 put-object --bucket lab --key doc --body /tmp/f --query VersionId --output text)
printf two > /tmp/f; v2=$(s3 put-object --bucket lab --key doc --body /tmp/f --query VersionId --output text)
cur=$(s3 get-object --bucket lab --key doc /tmp/o >/dev/null && cat /tmp/o)
old=$(s3 get-object --bucket lab --key doc --version-id "$v1" /tmp/o >/dev/null && cat /tmp/o)
dm=$(s3 delete-object --bucket lab --key doc --query VersionId --output text)
after=$(s3 get-object --bucket lab --key doc /tmp/o 2>&1 | grep -o 'NoSuchKey' | head -1)
counts=$(s3 list-object-versions --bucket lab --prefix doc --query "[length(Versions), length(DeleteMarkers)]" --output text | tr '\t' ' ')
s3 delete-object --bucket lab --key doc --version-id "$dm" >/dev/null
back=$(s3 get-object --bucket lab --key doc /tmp/o >/dev/null && cat /tmp/o)
echo "VERSIONS current=$cur by_version_id=$old after_delete=$after versions_and_markers=$counts after_removing_marker=$back"

# read after write and list after write
printf fresh > /tmp/f; s3 put-object --bucket lab --key raw/new --body /tmp/f >/dev/null
r=$(s3 get-object --bucket lab --key raw/new /tmp/o >/dev/null && cat /tmp/o)
l=$(s3 list-objects-v2 --bucket lab --prefix raw/ --query "length(Contents)" --output text)
echo "RAW read=$r listed=$l"

# conditional writes
printf a > /tmp/f; c1=$(s3 put-object --bucket lab --key once --body /tmp/f --if-none-match '*' --query ETag --output text 2>&1 | head -1)
c2=$(s3 put-object --bucket lab --key once --body /tmp/f --if-none-match '*' 2>&1 | grep -o 'PreconditionFailed' | head -1)
e1=$(s3 put-object --bucket lab --key cas --body /tmp/f --query ETag --output text)
printf b > /tmp/f; m1=$(s3 put-object --bucket lab --key cas --body /tmp/f --if-match "$e1" --query ETag --output text 2>&1 | head -1)
printf c > /tmp/f; m2=$(s3 put-object --bucket lab --key cas --body /tmp/f --if-match "$e1" 2>&1 | grep -o 'PreconditionFailed' | head -1)
echo "COND create_first=$( [ -n "$c1" ] && echo ok ) create_again=$c2 update_with_current_etag=$( [ -n "$m1" ] && echo ok ) update_with_stale_etag=$m2"

# Object Lock
s3 create-bucket --bucket locked --object-lock-enabled-for-bucket --create-bucket-configuration LocationConstraint=eu-west-1 >/dev/null
printf keep > /tmp/f
lv=$(s3 put-object --bucket locked --key r --body /tmp/f --object-lock-mode COMPLIANCE --object-lock-retain-until-date 2030-01-01T00:00:00Z --checksum-algorithm SHA256 --query VersionId --output text)
ld=$(s3 delete-object --bucket locked --key r --version-id "$lv" 2>&1 | grep -o 'AccessDenied' | head -1)
lm=$(s3 delete-object --bucket locked --key r --query DeleteMarker --output text 2>&1 | head -1)
lk=$(s3 get-object --bucket locked --key r --version-id "$lv" /tmp/o >/dev/null && cat /tmp/o)
echo "LOCK delete_version=$ld delete_without_version_marker=$lm locked_version_still=$lk"

# two writers each increment a counter N times: blind read-modify-write, then with If-Match and retries
N=${1:-20}
incr() {   # $1 = key, $2 = conditional (yes/no); prints the number of PreconditionFailed retries
  retries=0; i=0
  while [ $i -lt "$N" ]; do
    et=$(s3 get-object --bucket lab --key "$1" /tmp/c.$$ --query ETag --output text 2>/dev/null)
    n=$(( $(cat /tmp/c.$$) + 1 )); printf %s "$n" > /tmp/w.$$
    if [ "$2" = yes ]; then
      if s3 put-object --bucket lab --key "$1" --body /tmp/w.$$ --if-match "$et" >/dev/null 2>&1; then i=$((i + 1)); else retries=$((retries + 1)); fi
    else
      s3 put-object --bucket lab --key "$1" --body /tmp/w.$$ >/dev/null 2>&1; i=$((i + 1))
    fi
  done
  echo "$retries"
}
for mode in no yes; do
  printf 0 > /tmp/z; s3 put-object --bucket lab --key "counter-$mode" --body /tmp/z >/dev/null
  ( incr "counter-$mode" $mode > /tmp/r1 ) & ( incr "counter-$mode" $mode > /tmp/r2 ) & wait
  final=$(s3 get-object --bucket lab --key "counter-$mode" /tmp/o >/dev/null && cat /tmp/o)
  echo "RACE conditional=$mode increments=$((2 * N)) final=$final retries=$(( $(cat /tmp/r1) + $(cat /tmp/r2) ))"
done
