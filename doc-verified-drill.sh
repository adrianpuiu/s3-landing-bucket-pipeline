#!/usr/bin/env bash
# =============================================================================
# DOC-VERIFIED DRILL — promotes the skill's doc-verified addenda to live findings
# =============================================================================
# One-shot, region-locked, self-cleaning verification of the facts the skill
# carries as "doc-verified" (.agents/skills/aws-s3-data-transfer, addenda A–G).
#
#   C  ACLs on a new bucket       which ACL-bearing requests are accepted —
#                                 on a namespace bucket AND a classic one
#   A  conditional writes/deletes If-None-Match, If-Match, cp --no-overwrite
#   D  versioned-bucket deletion  delete markers, BucketNotEmpty, access points
#   E  CloudTrail data events     absent from event history; on with a selector
#                                 (run mode; trail started before B so the
#                                 ~5-minute delivery overlaps the wait)
#   B  event delivery, measured   uploads at +8/+77/+147 s and single probes at
#                                 +240/+300/+360/+420 s after the notification
#                                 config; per-key latency, duplicates, gaps
#
#   F (503 SlowDown) and G (presigned-URL expiry) are NOT drilled: F needs
#   >3,500 writes/s on one prefix, G needs temporary credentials to expire.
#
# Outcome categories
#   PASS         behaved as documented / as the drill expects
#   FAIL         drill defect, or a rejection the docs say cannot happen
#   SURPRISE     ACCEPTED where the docs say it fails (or vice-versa) — recorded
#                as evidence, not a defect
#   ANOMALY      observed, not yet explained
#   INCONCLUSIVE could not be determined in this run
# Only FAIL and an unverified teardown make the run exit non-zero.
#
# Cost: a few KB of S3 for ~15 minutes, < 100 CloudTrail data events, one SQS
# queue — effectively $0. The EXIT trap tears everything down and VERIFIES the
# teardown by effect. The trail is deleted before its log bucket: a trail whose
# bucket is gone retries delivery for 30 days and bills for the attempts.
#
# Usage:
#   ./doc-verified-drill.sh            # full drill (C A D E B E D4 E5) + teardown
#   ./doc-verified-drill.sh quick      # C A D B(4 min) only + teardown
#   ./doc-verified-drill.sh teardown   # teardown + verification only
#
# Names are deterministic, so a leftover from an interrupted run is detectable
# and re-runs converge.
# =============================================================================
set -uo pipefail
export AWS_PAGER="" PAGER=cat

REGION_DEFAULT="eu-north-1"
REGION="${AWS_DEFAULT_REGION:-$REGION_DEFAULT}"
MODE="${1:-run}"
PASS=0; FAILS=0; SURP=0; ANOM=0; INC=0; TD_OK=0
T0=$(date +%s)
RUNLOG="/tmp/s3-drill-$(date +%Y%m%d-%H%M%S).log"

if [ "$REGION" != "$REGION_DEFAULT" ]; then
    echo "REFUSING TO RUN: REGION=${REGION} but this project's assigned Region is ${REGION_DEFAULT}."
    exit 2
fi
export AWS_DEFAULT_REGION="$REGION"
for t in aws jq python3 gzip; do
    command -v "$t" >/dev/null 2>&1 || { echo "missing tool: $t"; exit 2; }
done
ACCOUNT=$(aws sts get-caller-identity --query Account --output text 2>/dev/null) \
    || { echo "no AWS identity"; exit 2; }

SUF="-${ACCOUNT}-${REGION}-an"
DRILL="s3-drill${SUF}"                            # account-regional namespace (Finding 1)
LOGS="s3-drilllogs${SUF}"                         # namespace; trail log bucket
ACLB="s3-drlacl${SUF}"                            # namespace; exists only if created WITH an ACL
PLAIN="s3-drillplain-${ACCOUNT}-${REGION}"        # classic bucket: the control for section C
QUEUE="s3-drill-events-${ACCOUNT}"
TRAIL="s3-drill-trail"
AP="s3-drill-ap"
CTARN="arn:aws:cloudtrail:${REGION}:${ACCOUNT}:trail/${TRAIL}"
ALL_BUCKETS=("$DRILL" "$LOGS" "$ACLB" "$PLAIN")
TMP=$(mktemp -d /tmp/s3-drill.XXXXXX)
exec > >(tee "$RUNLOG") 2>&1

step() { printf "\n\033[1;36m== %s ==\033[0m\n" "$*"; }
ok()   { printf "\033[1;32m  PASS\033[0m %s\n" "$*"; PASS=$((PASS+1)); }
bad()  { printf "\033[1;31m  FAIL\033[0m %s\n" "$*"; FAILS=$((FAILS+1)); }
sur()  { printf "\033[1;35m  SURPRISE\033[0m %s\n" "$*"; SURP=$((SURP+1)); }
ano()  { printf "\033[1;33m  ANOMALY\033[0m %s\n" "$*"; ANOM=$((ANOM+1)); }
inc()  { printf "\033[1;33m  INCONCLUSIVE\033[0m %s\n" "$*"; INC=$((INC+1)); }
note() { printf "       %s\n" "$*"; }
ver()  { printf "       | %s\n" "$*"; }
run()  { local d="$1"; shift; OUT=$(aws "$@" 2>"$TMP/e"); RC=$?; ERR=$(<"$TMP/e"); return 0; }
# the AWS CLI starts its error output with an EMPTY line — take the first non-blank one
err1() { grep -m1 -E '[^[:space:]]' "$TMP/e" 2>/dev/null; }
bucket_exists() { aws s3api head-bucket --bucket "$1" >/dev/null 2>&1; }
count_left() { aws s3api list-object-versions --bucket "$1" --output json 2>/dev/null \
    | jq '[.Versions[]?, .DeleteMarkers[]?] | length' 2>/dev/null || echo "?"; }

# one probe with an expectation: accept | reject | any
probe() {
    local expect="$1" desc="$2"; shift 2
    run "$desc" "$@"
    if [ "$RC" = 0 ]; then
        case "$expect" in
            accept) ok "$desc — ACCEPTED" ;;
            any)    note "OBS $desc — ACCEPTED" ;;
            *)      sur "$desc — ACCEPTED, although it was rejected before / the docs say it fails" ;;
        esac
    else
        case "$expect" in
            reject) ok "$desc — rejected" ;;
            any)    note "OBS $desc — rejected" ;;
            *)      bad "$desc — rejected, although it was accepted before / the docs say it is accepted" ;;
        esac
        ver "$(err1)"
    fi
}

# --- building blocks ---------------------------------------------------------
block_public() {
    aws s3api put-public-access-block --bucket "$1" --public-access-block-configuration \
        BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true \
        >/dev/null 2>&1
}

empty_bucket() {  # $1 = name — every version, every delete marker, stale uploads; verified by effect
    local b="$1" pass tok page del
    for pass in 1 2 3 4; do
        tok=""
        while :; do
            if [ -n "$tok" ]; then
                page=$(aws s3api list-object-versions --bucket "$b" --max-items 1000 --starting-token "$tok" --output json 2>/dev/null)
            else
                page=$(aws s3api list-object-versions --bucket "$b" --max-items 1000 --output json 2>/dev/null)
            fi
            [ -n "$page" ] || break
            # NOTE the parentheses: in jq "," binds tighter than "|", so
            #   [.Versions[]? | {Key,VersionId}, .DeleteMarkers[]? | {Key,VersionId}]
            # looks for DeleteMarkers INSIDE each version and silently returns none.
            del=$(jq -c '[(.Versions[]? | {Key, VersionId}), (.DeleteMarkers[]? | {Key, VersionId})] | select(length > 0)' <<<"$page" 2>/dev/null)
            if [ -n "$del" ]; then
                printf '{"Objects":%s,"Quiet":true}' "$del" > "$TMP/del.json"
                aws s3api delete-objects --bucket "$b" --delete "file://$TMP/del.json" >/dev/null 2>&1
            fi
            tok=$(jq -r '.NextToken // empty' <<<"$page" 2>/dev/null)
            [ -n "$tok" ] || break
        done
        aws s3api list-multipart-uploads --bucket "$b" --output json 2>/dev/null \
            | jq -r '.Uploads[]? | [.Key, .UploadId] | @tsv' 2>/dev/null \
            | while IFS=$'\t' read -r k u; do
                [ -n "$k" ] && aws s3api abort-multipart-upload --bucket "$b" --key "$k" --upload-id "$u" >/dev/null 2>&1
              done
        [ "$(count_left "$b")" = "0" ] && return 0
        sleep 3
    done
    return 1
}

teardown() {
    step "Teardown — trail first, then queue, then buckets"
    aws cloudtrail stop-logging --name "$TRAIL" >/dev/null 2>&1
    if aws cloudtrail delete-trail --name "$TRAIL" >/dev/null 2>&1; then ok "trail deleted"; else note "no trail to delete"; fi
    if bucket_exists "$DRILL"; then
        aws s3api put-bucket-notification-configuration --bucket "$DRILL" --notification-configuration '{}' >/dev/null 2>&1
    fi
    local qurl b arn
    qurl=$(aws sqs get-queue-url --queue-name "$QUEUE" --query QueueUrl --output text 2>/dev/null)
    if [ -n "$qurl" ]; then
        aws sqs delete-queue --queue-url "$qurl" >/dev/null 2>&1 && ok "queue deleted" || bad "queue delete failed"
    else
        note "no queue to delete"
    fi
    for b in "${ALL_BUCKETS[@]}"; do
        bucket_exists "$b" || continue
        empty_bucket "$b" || bad "$b: emptying left $(count_left "$b") versions/markers"
        # access points live in the S3 CONTROL API (s3control), not s3api
        aws s3control list-access-points --account-id "$ACCOUNT" --bucket "$b" \
            --query 'AccessPointList[].AccessPointArn' --output text 2>/dev/null | tr '\t' '\n' \
            | while read -r arn; do
                [ -n "$arn" ] && aws s3control delete-access-point --account-id "$ACCOUNT" --name "${arn##*/}" >/dev/null 2>&1
              done
        if aws s3api delete-bucket --bucket "$b" >/dev/null 2>&1; then ok "$b deleted"
        else bad "$b NOT deleted — $(count_left "$b") versions/markers left"; fi
    done
    verify_gone
    return 0
}

verify_gone() {
    step "Teardown verification — by effect, not exit code"
    local b i gone
    for b in "${ALL_BUCKETS[@]}"; do
        gone=0
        for i in 1 2 3 4 5 6; do        # a just-deleted bucket can transiently still resolve
            bucket_exists "$b" || { gone=1; break; }
            sleep 5
        done
        if [ "$gone" = 1 ]; then ok "$b: head-bucket 404"; else bad "$b still exists"; fi
    done
    if aws sqs get-queue-url --queue-name "$QUEUE" >/dev/null 2>&1; then bad "queue still exists"
    else ok "queue: NonExistentQueue"; fi
    if [ -n "$(aws cloudtrail describe-trails --trail-name-list "$TRAIL" --query 'trailList[].Name' --output text 2>/dev/null)" ]; then
        bad "trail still exists"
    else
        ok "trail: not found"
    fi
    [ "$FAILS" = 0 ] && TD_OK=1
    return 0
}

summary() {
    step "Summary"
    printf "  PASS %d | FAIL %d | SURPRISE %d | ANOMALY %d | INCONCLUSIVE %d | teardown verified: %s | elapsed %ss\n" \
        "$PASS" "$FAILS" "$SURP" "$ANOM" "$INC" "$([ "$TD_OK" = 1 ] && echo yes || echo NO)" "$(( $(date +%s) - T0 ))"
    note "run log: $RUNLOG"
    note "month-to-date spend through yesterday (all services): $(aws ce get-cost-and-usage \
        --time-period "Start=$(date +%Y-%m-01),End=$(date +%F)" --granularity MONTHLY \
        --metrics UnblendedCost --query 'ResultsByTime[0].Total.UnblendedCost.Amount' --output text 2>/dev/null || echo 'n/a') USD"
}

finish() {
    local rc=$?
    teardown
    summary
    [ "$rc" = 0 ] && [ "$FAILS" = 0 ] && [ "$TD_OK" = 1 ] && exit 0
    [ "$rc" = 0 ] && exit 1
    exit "$rc"
}
trap finish EXIT
trap 'exit 130' INT TERM

# =============================================================================
if [ "$MODE" = "teardown" ]; then
    step "Teardown-only mode — the EXIT trap performs teardown, verification and summary"
    exit 0
fi
case "$MODE" in run|quick) ;; *) echo "usage: $0 [run|quick|teardown]"; exit 2 ;; esac

step "Preflight"
note "mode $MODE · region $REGION · account ...${ACCOUNT: -4} · CLI $(aws --version | cut -d' ' -f1 | cut -d/ -f2)"
for b in "${ALL_BUCKETS[@]}"; do
    if bucket_exists "$b"; then bad "$b already exists — leftover; run '$0 teardown' first"; exit 3; fi
done
if aws sqs get-queue-url --queue-name "$QUEUE" >/dev/null 2>&1; then bad "queue $QUEUE already exists"; exit 3; fi
if [ -n "$(aws cloudtrail describe-trails --trail-name-list "$TRAIL" --query 'trailList[].Name' --output text 2>/dev/null)" ]; then
    bad "trail $TRAIL already exists"; exit 3
fi
note "trails in ${REGION} before the drill: $(aws cloudtrail describe-trails --query 'length(trailList)' --output text)"
CANON=$(aws s3api list-buckets --query 'Owner.ID' --output text 2>/dev/null)
printf '{"batch":"%s"}\n' "$(date +%s)" > "$TMP/f"; printf 'changed-content\n' > "$TMP/g"

run "create-bucket $DRILL" s3api create-bucket --bucket "$DRILL" --bucket-namespace account-regional \
    --create-bucket-configuration "LocationConstraint=${REGION}"
[ "$RC" = 0 ] || { bad "create-bucket $DRILL: $(err1)"; exit 1; }
block_public "$DRILL"
aws s3api put-bucket-versioning --bucket "$DRILL" --versioning-configuration Status=Enabled >/dev/null 2>&1
note "$DRILL created (account-regional namespace), versioning enabled"
note "  encryption:   $(aws s3api get-bucket-encryption --bucket "$DRILL" --query 'ServerSideEncryptionConfiguration.Rules' --output json 2>/dev/null | jq -c . 2>/dev/null)"
note "  public access: $(aws s3api get-public-access-block --bucket "$DRILL" --query 'PublicAccessBlockConfiguration' --output json 2>/dev/null | jq -c . 2>/dev/null)"

# =============================================================================
step "C — ACLs on new buckets: which ACL-bearing requests are accepted, which are rejected"
note "live rule under test: an ACL is accepted only when it is equivalent to the OWNER holding FULL CONTROL;"

step "C (namespace bucket)"
note "ObjectOwnership: $(aws s3api get-bucket-ownership-controls --bucket "$DRILL" --query 'OwnershipControls.Rules[0].ObjectOwnership' --output text 2>/dev/null)"
probe accept "C1 [ns] PUT object, --acl bucket-owner-full-control (canned)" s3api put-object --bucket "$DRILL" --key acl/bofc.txt --body "$TMP/f" --acl bucket-owner-full-control
probe accept "C2 [ns] PUT object, --acl private (canned)" s3api put-object --bucket "$DRILL" --key acl/private.txt --body "$TMP/f" --acl private
probe reject "C3 [ns] PUT object, --acl public-read (canned)" s3api put-object --bucket "$DRILL" --key acl/public.txt --body "$TMP/f" --acl public-read
probe accept "C4 [ns] PUT object, --grant-full-control id=<owner>" s3api put-object --bucket "$DRILL" --key acl/grant.txt --body "$TMP/f" --grant-full-control "id=${CANON}"
probe reject "C5 [ns] PUT object, --grant-read id=<owner>" s3api put-object --bucket "$DRILL" --key acl/grantread.txt --body "$TMP/f" --grant-read "id=${CANON}"
probe reject "C6 [ns] PUT object, --grant-read uri=<AllUsers group>" s3api put-object --bucket "$DRILL" --key acl/grantall.txt --body "$TMP/f" --grant-read "uri=http://acs.amazonaws.com/groups/global/AllUsers"
probe reject "C7 [ns] PUT bucket ACL, --acl private" s3api put-bucket-acl --bucket "$DRILL" --acl private
probe accept "C8 [ns] create-bucket --acl private" s3api create-bucket --bucket "$ACLB" --bucket-namespace account-regional --acl private --create-bucket-configuration "LocationConstraint=${REGION}"
bucket_exists "$ACLB" && note "NOTE: $ACLB exists — the EXIT trap will remove it"

step "C (classic bucket — the control)"
probe accept "C9 [classic] create-bucket --acl private" s3api create-bucket --bucket "$PLAIN" --acl private --create-bucket-configuration "LocationConstraint=${REGION}"
if ! bucket_exists "$PLAIN"; then
    run "create-bucket $PLAIN" s3api create-bucket --bucket "$PLAIN" --create-bucket-configuration "LocationConstraint=${REGION}"
    [ "$RC" = 0 ] && { block_public "$PLAIN"; note "$PLAIN created (classic, no namespace header)"; } \
        || inc "a classic bucket cannot be created in this account: $(err1)"
fi
if bucket_exists "$PLAIN"; then
    note "ObjectOwnership: $(aws s3api get-bucket-ownership-controls --bucket "$PLAIN" --query 'OwnershipControls.Rules[0].ObjectOwnership' --output text 2>/dev/null)"
    note "encryption: $(aws s3api get-bucket-encryption --bucket "$PLAIN" --query 'ServerSideEncryptionConfiguration.Rules' --output json 2>/dev/null | jq -c . 2>/dev/null)"
    probe accept "C10 [classic] PUT object, --acl bucket-owner-full-control (canned)" s3api put-object --bucket "$PLAIN" --key acl/bofc.txt --body "$TMP/f" --acl bucket-owner-full-control
    probe accept "C11 [classic] PUT object, --acl private (canned)" s3api put-object --bucket "$PLAIN" --key acl/private.txt --body "$TMP/f" --acl private
    probe reject "C12 [classic] PUT object, --acl public-read (canned)" s3api put-object --bucket "$PLAIN" --key acl/public.txt --body "$TMP/f" --acl public-read
    probe accept "C13 [classic] PUT object, --grant-full-control id=<owner>" s3api put-object --bucket "$PLAIN" --key acl/grant.txt --body "$TMP/f" --grant-full-control "id=${CANON}"
    probe reject "C14 [classic] PUT object, --grant-read id=<owner>" s3api put-object --bucket "$PLAIN" --key acl/grantread.txt --body "$TMP/f" --grant-read "id=${CANON}"
    probe reject "C15 [classic] PUT object, --grant-read uri=<AllUsers group>" s3api put-object --bucket "$PLAIN" --key acl/grantall.txt --body "$TMP/f" --grant-read "uri=http://acs.amazonaws.com/groups/global/AllUsers"
    probe reject "C16 [classic] PUT bucket ACL, --acl private" s3api put-bucket-acl --bucket "$PLAIN" --acl private
fi
note "bucket ACL as S3 reports it (a read, not a write): $(aws s3api get-bucket-acl --bucket "$DRILL" --output json 2>/dev/null | jq -c '{Owner: (.Owner.ID[0:6] + "…"), Grants: [.Grants[]? | {Grantee: .Grantee.Type, Permission}]}' 2>/dev/null)"

# =============================================================================
step "A — conditional writes and deletes"
run "A1" s3api put-object --bucket "$DRILL" --key cond/record.json --body "$TMP/f" --if-none-match "*" --output json
if [ "$RC" = 0 ]; then ok "A1 first write with If-None-Match \"*\" succeeds (key absent)"
else bad "A1 rejected: $(err1)"; fi
run "A2" s3api put-object --bucket "$DRILL" --key cond/record.json --body "$TMP/g" --if-none-match "*"
if [ "$RC" != 0 ] && grep -qiE "Precondition" <<<"$ERR"; then
    ok "A2 the same write again is refused — S3 evaluated the precondition"; ver "$(err1)"
else bad "A2 second conditional write was not refused (RC=$RC)"; fi
run "A3" s3api put-object --bucket "$DRILL" --key cond/record.json --body "$TMP/g" --output json
if [ "$RC" = 0 ]; then ok "A3 the same PUT without the precondition overwrites (new version $(jq -r '.VersionId' <<<"$OUT"))"
else bad "A3 plain PUT failed: $(err1)"; fi
run "A4a" s3 cp "$TMP/f" "s3://$DRILL/cond/rec2.json" --no-overwrite
if [ "$RC" = 0 ]; then ok "A4a aws s3 cp --no-overwrite uploads when the key is absent"
else bad "A4a: RC=$RC $(err1)"; fi
ET_BEFORE=$(aws s3api head-object --bucket "$DRILL" --key cond/rec2.json --query ETag --output text 2>/dev/null)
run "A4b" s3 cp "$TMP/g" "s3://$DRILL/cond/rec2.json" --no-overwrite
ET_AFTER=$(aws s3api head-object --bucket "$DRILL" --key cond/rec2.json --query ETag --output text 2>/dev/null)
if [ -n "$ET_BEFORE" ] && [ "$ET_BEFORE" = "$ET_AFTER" ]; then
    ok "A4b with the key present, cp --no-overwrite leaves the object untouched — and exits ${RC}"
    ver "stdout: $(tr -s ' ' <<<"$(tail -n1 <<<"$OUT")")"; ver "stderr: $(grep -m1 -E '[^[:space:]]' "$TMP/e")"
    [ "$RC" = 0 ] && note "OBS a skipped file is NOT an error for the CLI — a script cannot detect it by exit code"
else bad "A4b --no-overwrite did not protect the object (RC=$RC, before=$ET_BEFORE after=$ET_AFTER)"; fi

aws s3api put-object --bucket "$DRILL" --key cond/del.txt --body "$TMP/f" >/dev/null 2>&1
ET=$(aws s3api head-object --bucket "$DRILL" --key cond/del.txt --query ETag --output text); ETR=${ET//\"/}
note "ETag as returned by head-object: $ET"
run "A5" s3api delete-object --bucket "$DRILL" --key cond/del.txt --if-match "00000000000000000000000000000000"
if [ "$RC" != 0 ] && grep -qiE "Precondition" <<<"$ERR"; then
    ok "A5 conditional delete with a wrong ETag is refused"; ver "$(err1)"
else bad "A5 wrong-ETag delete was not refused (RC=$RC)"; fi
run "A6" s3api delete-object --bucket "$DRILL" --key cond/del.txt --if-match "$ETR"
if [ "$RC" = 0 ]; then ok "A6 If-Match takes the UNQUOTED ETag — delete accepted"
else
    run "A6q" s3api delete-object --bucket "$DRILL" --key cond/del.txt --if-match "$ET"
    if [ "$RC" = 0 ]; then ok "A6 If-Match needs the QUOTED ETag ($ET) — delete accepted"
    else bad "A6 conditional delete failed with both ETag forms: $(err1)"; fi
fi
run "A7" s3api put-object --bucket "$DRILL" --key cond/del.txt --body "$TMP/g" --if-none-match "*" --output json
if [ "$RC" = 0 ]; then ok "A7 If-None-Match succeeds when the current version is a delete marker"
else bad "A7 write after a delete marker was refused: $(err1)"; fi

# =============================================================================
step "D — deleting a versioned bucket"
aws s3api put-object --bucket "$DRILL" --key dm/data.txt --body "$TMP/f" >/dev/null 2>&1
aws s3api delete-object --bucket "$DRILL" --key dm/data.txt >/dev/null 2>&1      # no version id
D1=$(aws s3api list-object-versions --bucket "$DRILL" --prefix dm/ --output json \
    | jq -c '{Versions: (.Versions // [] | length), Markers: (.DeleteMarkers // [] | length)}')
aws s3api delete-object --bucket "$DRILL" --key dm/data.txt >/dev/null 2>&1      # again
D2=$(aws s3api list-object-versions --bucket "$DRILL" --prefix dm/ --output json \
    | jq -c '{Versions: (.Versions // [] | length), Markers: (.DeleteMarkers // [] | length)}')
if [ "$D1" = '{"Versions":1,"Markers":1}' ] && [ "$D2" = '{"Versions":1,"Markers":2}' ]; then
    ok "D1 a version-less delete adds a marker; a second one adds ANOTHER ($D1 -> $D2)"
else bad "D1 unexpected counts: $D1 -> $D2"; fi
run "D2" s3api head-object --bucket "$DRILL" --key dm/data.txt
if [ "$RC" != 0 ] && grep -qE "404|Not Found" <<<"$ERR"; then
    ok "D2 a plain HEAD says 404 while the original version still exists"; ver "$(err1)"
else bad "D2 HEAD did not return 404 (RC=$RC)"; fi
run "D3" s3api delete-bucket --bucket "$DRILL"
if [ "$RC" != 0 ] && grep -q BucketNotEmpty <<<"$ERR"; then
    ok "D3 delete-bucket refuses: BucketNotEmpty"; ver "$(err1)"
else bad "D3 delete-bucket did not return BucketNotEmpty (RC=$RC)"; fi

# =============================================================================
# E (part 1) — start the trail BEFORE section B, so CloudTrail's ~5-minute
# delivery time overlaps the event observation instead of adding to it.
E_ON=0
if [ "$MODE" = "run" ]; then
    step "E — CloudTrail data events (part 1): trail + selector, logging started"
    run "log-bucket" s3api create-bucket --bucket "$LOGS" --bucket-namespace account-regional \
        --create-bucket-configuration "LocationConstraint=${REGION}"
    if [ "$RC" != 0 ]; then inc "log bucket not created — section E skipped: $(err1)"; else
        block_public "$LOGS"
        cat > "$TMP/ctpolicy.json" <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {"Sid": "AWSCloudTrailAclCheck20150319", "Effect": "Allow",
     "Principal": {"Service": "cloudtrail.amazonaws.com"}, "Action": "s3:GetBucketAcl",
     "Resource": "arn:aws:s3:::${LOGS}",
     "Condition": {"StringEquals": {"aws:SourceArn": "${CTARN}"}}},
    {"Sid": "AWSCloudTrailWrite20150319", "Effect": "Allow",
     "Principal": {"Service": "cloudtrail.amazonaws.com"}, "Action": "s3:PutObject",
     "Resource": "arn:aws:s3:::${LOGS}/AWSLogs/${ACCOUNT}/*",
     "Condition": {"StringEquals": {"s3:x-amz-acl": "bucket-owner-full-control", "aws:SourceArn": "${CTARN}"}}}
  ]
}
EOF
        run "policy" s3api put-bucket-policy --bucket "$LOGS" --policy "file://$TMP/ctpolicy.json"
        [ "$RC" = 0 ] || bad "log-bucket policy: $(err1)"
        # "Selectors don't support the use of wildcards like *": an Equals with /* is ACCEPTED and matches nothing
        jq -n --arg pfx "arn:aws:s3:::${DRILL}/" \
            '[{Name: "ManagementEvents", FieldSelectors: [{Field: "eventCategory", Equals: ["Management"]}]},
              {Name: "S3ObjectDataEvents", FieldSelectors: [{Field: "eventCategory", Equals: ["Data"]},
                {Field: "resources.type", Equals: ["AWS::S3::Object"]}, {Field: "resources.ARN", "StartsWith": [$pfx]}]}]' \
            > "$TMP/selectors.json"
        run "trail" cloudtrail create-trail --name "$TRAIL" --s3-bucket-name "$LOGS" \
            --no-is-multi-region-trail --no-enable-log-file-validation --output json
        if [ "$RC" != 0 ]; then
            inc "E1 create-trail not possible in this account: $(err1)"
        else
            ok "E1 single-Region trail created on $LOGS"
            run "selectors" cloudtrail put-event-selectors --trail-name "$TRAIL" --advanced-event-selectors "file://$TMP/selectors.json"
            [ "$RC" = 0 ] && ok "E2 data-event selector: S3 objects with resources.ARN StartsWith arn:aws:s3:::${DRILL}/" \
                || bad "E2 put-event-selectors: $(err1)"
            aws cloudtrail start-logging --name "$TRAIL" >/dev/null 2>&1
            note "trail: IsLogging=$(aws cloudtrail get-trail-status --name "$TRAIL" --query IsLogging --output text 2>/dev/null) · LatestDeliveryError=[$(aws cloudtrail get-trail-status --name "$TRAIL" --query LatestDeliveryError --output text 2>/dev/null)]"
            PKEY="audit/probe-$(date +%s).txt"; PT=$(date -u +%H:%M:%SZ)
            aws s3api put-object --bucket "$DRILL" --key "$PKEY" --body "$TMP/f" >/dev/null 2>&1
            aws s3api delete-object --bucket "$DRILL" --key "$PKEY" >/dev/null 2>&1
            note "wrote and deleted $PKEY at ${PT}Z (its events are looked for after section B)"
            E_ON=1
        fi
    fi
fi

# =============================================================================
step "B — event delivery, measured: does a FRESH notification config emit ObjectCreated events?"
touch "$TMP/events.tsv" "$TMP/probes.tsv"
run "queue" sqs create-queue --queue-name "$QUEUE" --output json
QURL=$(jq -r '.QueueUrl // empty' <<<"$OUT")
QARN=$(aws sqs get-queue-attributes --queue-url "$QURL" --attribute-names QueueArn --query 'Attributes.QueueArn' --output text 2>/dev/null)
if [ -z "$QARN" ]; then
    inc "queue not created — section B skipped: $(err1)"
else
    jq -n --arg arn "$QARN" --arg acct "$ACCOUNT" \
        '{Policy: ({Version: "2012-10-17", Statement: [{Sid: "AllowS3EventNotification", Effect: "Allow",
          Principal: {Service: "s3.amazonaws.com"}, Action: "sqs:SendMessage", Resource: $arn,
          Condition: {StringEquals: {"aws:SourceAccount": $acct}}}] } | tojson)}' > "$TMP/attrs.json"
    jq -n --arg arn "$QARN" '{QueueConfigurations: [{QueueArn: $arn, Events: ["s3:ObjectCreated:*"],
        Filter: {Key: {FilterRules: [{Name: "prefix", Value: "events/"}]}}}]}' > "$TMP/notify.json"
    aws sqs set-queue-attributes --queue-url "$QURL" --attributes "file://$TMP/attrs.json" >/dev/null 2>&1

    drain() {  # $1 = long-poll seconds: receive up to 10, record each message, delete it
        local msgs mid sent ev key rh
        msgs=$(aws sqs receive-message --queue-url "$QURL" --max-number-of-messages 10 --wait-time-seconds "$1" \
                 --attribute-names SentTimestamp --output json 2>/dev/null) || return 0
        [ -n "$msgs" ] || return 0
        while IFS=$'\t' read -r mid sent ev key; do
            [ -n "$mid" ] || continue
            printf '%s\t%s\t%s\t%s\t%s\n' "$mid" "$sent" "$ev" "$key" "$(date +%s)" >> "$TMP/events.tsv"
            rh=$(printf '%s' "$msgs" | jq -r --arg m "$mid" '.Messages[]? | select(.MessageId == $m) | .ReceiptHandle' 2>/dev/null)
            [ -n "$rh" ] && aws sqs delete-message --queue-url "$QURL" --receipt-handle "$rh" >/dev/null 2>&1
        done < <(printf '%s' "$msgs" | jq -r '.Messages[]? | [.MessageId, (.Attributes.SentTimestamp // "0"),
              (.Body | fromjson | (.Event? // (.Records[0].eventName? // "?"))),
              (.Body | fromjson | (.Records[0].s3.object.key? // "-"))] | @tsv' 2>/dev/null)
    }
    poll_until() { local d=$(( $(date +%s) + $1 )); while [ "$(date +%s)" -lt "$d" ]; do drain 5; done; }
    upload_group() {  # $1 = g1|g2|g3 : 4 data files, then the manifest; plus one object OUTSIDE the prefix filter
        local g="$1" i
        for i in 1 2 3 4; do
            aws s3api put-object --bucket "$DRILL" --key "events/${g}-data${i}.bin" --body "$TMP/f" >/dev/null 2>&1
        done
        aws s3api put-object --bucket "$DRILL" --key "events/${g}-MANIFEST.sha256" --body "$TMP/f" >/dev/null 2>&1
        aws s3api put-object --bucket "$DRILL" --key "other/${g}-ignored.bin" --body "$TMP/f" >/dev/null 2>&1
        date +%s
    }
    CFG_T=$(date +%s)
    run "notify" s3api put-bucket-notification-configuration --bucket "$DRILL" --notification-configuration "file://$TMP/notify.json"
    [ "$RC" = 0 ] && ok "B0 notification config accepted (queue policy as stringified JSON — Finding 3)" \
        || bad "B0 put-bucket-notification-configuration: $(err1)"
    d=$(( CFG_T + 120 ))
    while [ "$(date +%s)" -lt "$d" ]; do
        drain 5
        TS=$(awk -F'\t' '$3 == "s3:TestEvent" { print $2; exit }' "$TMP/events.tsv")
        [ -n "$TS" ] && break
    done
    if [ -n "${TS:-}" ]; then ok "B1 s3:TestEvent enqueued $(( ${TS:0:${#TS}-3} - CFG_T ))s after the config was set"
    else ano "B1 no s3:TestEvent within 120s"; fi
    T1=$(upload_group g1); poll_until 60
    T2=$(upload_group g2); poll_until 60
    T3=$(upload_group g3); poll_until 90
    O1=$((T1-CFG_T)); O2=$((T2-CFG_T)); O3=$((T3-CFG_T))
    for off in 240 300 360 420; do
        while [ $(( $(date +%s) - CFG_T )) -lt "$off" ]; do drain 2; done
        aws s3api put-object --bucket "$DRILL" --key "events/p${off}s.bin" --body "$TMP/f" >/dev/null 2>&1
        printf '%s\t%s\n' "$off" "$(date +%s)" >> "$TMP/probes.tsv"
    done
    poll_until 45
    END_OFF=$(( $(date +%s) - CFG_T ))
    note "uploads at +${O1}s (g1: 5 objects), +${O2}s (g2), +${O3}s (g3), then single probes at +240/+300/+360/+420s; observed to +${END_OFF}s"

    # arrival + latency per key: latency = SentTimestamp − (LastModified | upload time), ±1s
    key_stat() {  # $1 key, $2 epoch of upload ('' = use LastModified) → sets N, FIRST, LAT
        local lm lmep
        N=$(awk -F'\t' -v k="$1" '$4 == k { print $1 }' "$TMP/events.tsv" | sort -u | wc -l)
        FIRST=$(awk -F'\t' -v k="$1" '$4 == k { print $2 }' "$TMP/events.tsv" | sort -n | head -1)
        if [ "$N" -gt 0 ]; then
            if [ -n "${2:-}" ]; then lmep="$2"; else
                lm=$(aws s3api head-object --bucket "$DRILL" --key "$1" --query LastModified --output text 2>/dev/null)
                lmep=$(date -d "$lm" +%s 2>/dev/null || echo 0)
            fi
            LAT=$(( ${FIRST:0:${#FIRST}-3} - lmep ))
        else
            LAT=""
        fi
    }
    TOT_REC=0; TOT_EXP=0; LMIN=9999; LMAX=0; DUPS=0; MISSING=""; ARRIVED=""
    for pair in "g1:$O1" "g2:$O2" "g3:$O3"; do
        g="${pair%%:*}"; off="${pair##*:}"; exp=0; rec=0; lmin=9999; lmax=0; miss=""
        for k1 in data1.bin data2.bin data3.bin data4.bin MANIFEST.sha256; do
            key="events/${g}-${k1}"; exp=$((exp+1)); key_stat "$key"
            TOT_EXP=$((TOT_EXP+1))
            if [ "$N" -gt 0 ]; then
                rec=$((rec+1)); TOT_REC=$((TOT_REC+1))
                [ "$LAT" -lt "$lmin" ] && lmin=$LAT; [ "$LAT" -gt "$lmax" ] && lmax=$LAT
                [ "$N" -gt 1 ] && DUPS=$((DUPS+1))
            else
                miss="$miss ${g}-${k1}"
            fi
        done
        [ "$lmin" -lt "$LMIN" ] && LMIN=$lmin; [ "$lmax" -gt "$LMAX" ] && LMAX=$lmax
        MISSING="$MISSING$miss"
        note "group ${g} (+${off}s): received ${rec}/${exp}" $([ "$rec" -gt 0 ] && echo "· latency ${lmin}..${lmax}s") $([ -n "$miss" ] && echo "· missing:[${miss} ]")
        [ "$rec" -gt 0 ] && ARRIVED="$ARRIVED +${off}s(${rec}/${exp})"
    done
    while read -r off up; do
        [ -n "$off" ] || continue
        key_stat "events/p${off}s.bin" "$up"; TOT_EXP=$((TOT_EXP+1))
        if [ "$N" -gt 0 ]; then
            TOT_REC=$((TOT_REC+1)); ARRIVED="$ARRIVED +${off}s"; note "probe +${off}s: event arrived, latency ${LAT}s, copies: ${N}"
            [ "$LAT" -lt "$LMIN" ] && LMIN=$LAT; [ "$LAT" -gt "$LMAX" ] && LMAX=$LAT; [ "$N" -gt 1 ] && DUPS=$((DUPS+1))
        else
            note "probe +${off}s: NO event by +${END_OFF}s"; MISSING="$MISSING p${off}s"
        fi
    done < "$TMP/probes.tsv"
    [ "$DUPS" -gt 0 ] && note "keys whose event arrived more than once: ${DUPS}"
    if [ "$TOT_REC" = 0 ]; then
        ano "B2 no ObjectCreated event at all within +${END_OFF}s of the config (${TOT_EXP} uploads) — the TestEvent alone is not evidence that object events will flow"
    else
        FIRSTOFF=$(sed -E 's/^ \+([0-9]+)s.*/\1/' <<<"$ARRIVED")
        EARLY_MISSING=$(printf '%s\n' $MISSING | sed -E 's/^(g[123]|p[0-9]+s).*/\1/' | sort -u | tr '\n' ' ')
        if [ "$TOT_REC" = "$TOT_EXP" ]; then
            ok "B2 every one of ${TOT_EXP} uploads produced its event; latency ${LMIN}..${LMAX}s"
        else
            ano "B2 $((TOT_EXP-TOT_REC))/${TOT_EXP} uploads produced no event by +${END_OFF}s — earliest arrival was for the +${FIRSTOFF}s upload; never seen: ${EARLY_MISSING}"
        fi
    fi
    LEAK=$(awk -F'\t' '$4 ~ /^other\// { c++ } END { print c+0 }' "$TMP/events.tsv")
    if [ "$LEAK" = 0 ]; then [ "$TOT_REC" -gt 0 ] && ok "B3 prefix filter holds: none of the 3 objects outside events/ produced a message" \
        || note "B3 filter check not meaningful: no events at all were delivered"
    else bad "B3 the prefix filter leaked ${LEAK} message(s)"; fi
fi

# =============================================================================
if [ "$E_ON" = 1 ]; then
    step "E — CloudTrail data events (part 2): the audit trail"
    found=1; waited=0
    fetch_logs() {  # downloads every log file; sets NFILES, NRECORDS, NDATA, FOUND
        rm -f "$TMP"/ct-*.json.gz
        aws s3api list-objects-v2 --bucket "$LOGS" --query 'Contents[].Key' --output json 2>/dev/null \
            | jq -r '.[]?' | while read -r k; do
                [ -n "$k" ] && aws s3api get-object --bucket "$LOGS" --key "$k" "$TMP/ct-$(date +%s%N).json.gz" >/dev/null 2>&1
              done
        NFILES=$(ls "$TMP"/ct-*.json.gz 2>/dev/null | wc -l)
        NRECORDS=$(cat "$TMP"/ct-*.json.gz 2>/dev/null | gzip -dc 2>/dev/null | jq -s 'length' 2>/dev/null)
        NDATA=$(cat "$TMP"/ct-*.json.gz 2>/dev/null | gzip -dc 2>/dev/null | jq -s '[.[] | select(.resources[0].type? == "AWS::S3::Object")] | length' 2>/dev/null)
        if cat "$TMP"/ct-*.json.gz 2>/dev/null | gzip -dc 2>/dev/null \
            | jq -e --arg k "$PKEY" 'select(.eventName == "PutObject" or .eventName == "DeleteObject") | select((.resources[0].ARN? // "") | endswith($k))' >/dev/null 2>&1; then
            FOUND=1
        else
            FOUND=0
        fi
    }
    while :; do
        fetch_logs
        [ "$FOUND" = 1 ] && break
        [ "$waited" -ge 180 ] && break
        sleep 30; waited=$((waited + 30))
    done
    note "log files: ${NFILES:-0} · records parsed: ${NRECORDS:-0} · S3 object-level records: ${NDATA:-0} (after section B plus ${waited}s)"
    if [ "${NFILES:-0}" -gt 0 ] && [ "${NRECORDS:-0}" = 0 ]; then
        bad "E3 log files were delivered but no record could be parsed — drill defect, fix before trusting any verdict here"
    elif [ "${NRECORDS:-0}" = 0 ]; then
        inc "E3 no log file delivered within the window — stays doc-verified"
    else
        note "records by eventName (top 8):"
        cat "$TMP"/ct-*.json.gz 2>/dev/null | gzip -dc 2>/dev/null | jq -r '.eventName // empty' 2>/dev/null | sort | uniq -c | sort -rn | head -8 | sed 's/^/         /'
        if [ "$FOUND" = 1 ]; then
            ok "E3 object-level events for $PKEY are in the log — the 'who deleted this object' answer:"
            cat "$TMP"/ct-*.json.gz 2>/dev/null | gzip -dc 2>/dev/null \
                | jq -c --arg k "$PKEY" 'select(.eventName == "PutObject" or .eventName == "DeleteObject") | select((.resources[0].ARN? // "") | endswith($k))
                    | {eventTime, eventName, identityType: .userIdentity.type, identity: (.userIdentity.arn // .userIdentity.accountId), ip: .sourceIPAddress, object: (.resources[0].ARN | split("/")[1])}' \
                | sed 's/^/       | /'
        elif [ "${NDATA:-0}" = 0 ]; then
            ano "E3 ${NRECORDS} records parsed but none is an S3 object-level event — selector or delivery, not parsing"
        else
            inc "E3 object-level events are logged, but the probe's were not among them"
        fi
    fi
fi

# =============================================================================
step "D4 — an attached access point blocks bucket deletion (bucket emptied first)"
if empty_bucket "$DRILL"; then
    run "AP" s3control create-access-point --account-id "$ACCOUNT" --bucket "$DRILL" --name "$AP" --output json
    if [ "$RC" = 0 ]; then
        ok "D4a access point created via s3control: $(jq -r '.AccessPointArn // .AccessPointAlias // "?"' <<<"$OUT" | cut -c1-80)"
        run "D4" s3api delete-bucket --bucket "$DRILL"
        if [ "$RC" != 0 ]; then ok "D4 delete-bucket refused while an access point is attached"; ver "$(err1)"
        else bad "D4 bucket deleted despite its access point"; fi
        run "AP-delete" s3control delete-access-point --account-id "$ACCOUNT" --name "$AP"
        [ "$RC" = 0 ] && note "access point removed" || bad "access point not removed: $(err1)"
    else
        inc "access point not created: $(err1)"
    fi
else
    inc "bucket could not be emptied ($(count_left "$DRILL") left) — access-point probe skipped"
fi

if [ "$MODE" = "run" ]; then
    step "E5 — event history: object-level actions are absent; management events are the control"
    ctl=0
    for i in 1 2 3 4; do
        ctl=$(aws cloudtrail lookup-events --lookup-attributes AttributeKey=EventName,AttributeValue=CreateBucket \
            --query 'length(Events)' --output text 2>/dev/null)
        [ "${ctl:-0}" != "0" ] && break
        [ "$i" = 4 ] && break; note "control (CreateBucket) not visible in event history yet — waiting 30s"; sleep 30
    done
    objs=$(aws cloudtrail lookup-events --lookup-attributes AttributeKey=EventName,AttributeValue=PutObject \
        --query 'length(Events)' --output text 2>/dev/null)
    note "event history in ${REGION}: CreateBucket=${ctl} · PutObject=${objs}"
    if [ "${ctl:-0}" != 0 ] && [ "${objs:-x}" = "0" ]; then
        ok "E5 PutObject never appears in event history; CreateBucket does (control)"
    elif [ "${ctl:-0}" = "0" ]; then
        inc "E5 control not visible yet (event-history lag) — inconclusive"
    else
        sur "E5 PutObject IS in event history (${objs}) — doc claim wrong"
    fi
fi

step "Drill steps complete — teardown follows (EXIT trap)"
exit 0
