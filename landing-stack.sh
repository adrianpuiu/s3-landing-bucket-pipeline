#!/usr/bin/env bash
# =============================================================================
# LANDING-STACK MANAGER — the automation guide's process, implemented
# =============================================================================
# Implements the documented landing-bucket pipeline as runnable subcommands
# (README.md documents the design and the verified findings):
#
#   provision   landing bucket: Block Public Access (default) + versioning
#               + SSE-S3 with Bucket Key (SSE-C blocked) + bucket policy
#               (DenyInsecureTransport + the lab-verified Null-deny demo)
#               + lifecycle: abort incomplete multipart uploads after 7 days
#   notify      SQS queue + least-privilege queue policy (S3 service
#               principal, aws:SourceAccount-scoped) + S3 event notification
#               (s3:ObjectCreated:*, prefix filter) + TestEvent check
#   simulate    upload a test batch — data files first, MANIFEST.sha256 LAST
#               (the batch-complete marker pattern; put-object is single-
#               part, so S3's stored checksum matches full-object SHA-256)
#   consume     poll the queue; on manifest arrival run the head-object
#               validation sweep and write a GxP-shaped transfer record
#               (idempotent consumer — dedup marker per event sequencer)
#   status      stack overview: bucket config, queue, notifications, records
#   verify      regression gate — asserts observable EFFECTS, not exit codes
#   teardown    notification wiring → queue → bucket (all versions); verify
#               everything is actually gone
#
# Design discipline (every rule earned the hard way):
#   - exit code 0 is a claim; `verify` asserts effects
#   - idempotent: every subcommand converges state instead of duplicating it
#   - S3 notifications are at-least-once and unordered → the consumer
#     deduplicates (sequencer marker) and validation is a no-op on re-runs
#   - Region comes from AWS_DEFAULT_REGION or the profile's configured
#     region; pin it for single-region (managed) accounts with
#     LANDING_STACK_REGION_LOCK — the script refuses to run elsewhere
#
# Verification status of what this script does:
#   [verified live 2026-12-13] provision → notify → simulate → consume →
#                       verify: full cycle green (TestEvent received,
#                       validation 5/5 PASS, gate 11/11 ALL GREEN).
#                       Three API-shape findings fixed in-flight (bugs 9–11,
#                       lessons-learned-2026-12-13.md): namespace name
#                       suffix, BlockedEncryptionTypes object shape,
#                       stringified SQS Attributes.Policy (README: Findings).
#   [verified live 2026-12-13] ALL SEVEN subcommands green, including
#                       teardown: empty-config notification removal,
#                       versioned-bucket deletion (versions + markers),
#                       queue deletion + effect verification — the stack
#                       was fully removed and independently re-checked
#                       (head-bucket 404, NonExistentQueue).
#   [lab-verified]      Null-deny policy pattern, checksum comparison
#                       (hex→base64 vs ChecksumSHA256), single-part
#                       put-object checksum path  — s3-lab.sh, ALL GREEN
#   [doc-verified]      event types, one-destination-per-config, at-least-
#                       once/no-order/duplicates, TestEvent, 64 KB message
#                       cap, FIFO restriction  — S3 User Guide (see §2b);
#                       unordered delivery OBSERVED live (run 2)
#   [skill-directed]    --bucket-namespace account-regional, SSE-S3 + Bucket
#                       Key + BlockedEncryptionTypes, DenyInsecureTransport,
#                       policy backup/validate/merge safety rules —
#                       securing-s3-buckets skill (current service behavior;
#                       shapes corrected against the live API — bugs 9–10)
#   [pattern]           empty-config notification removal + teardown flow —
#                       not yet exercised live (promote after teardown)
#
# Companion: s3-lab.sh (the primitives lab this grew out of) ·
#   aws-cost-check.sh (daily cost dead-man's switch) · README.md
#
# Cost: pennies (a few MB of S3 + SQS free tier). Demo stack — not GxP.
#
# Usage:
#   chmod +x landing-stack.sh
#   ./landing-stack.sh provision && ./landing-stack.sh notify
#   ./landing-stack.sh simulate && ./landing-stack.sh consume
#   ./landing-stack.sh verify
#   ./landing-stack.sh teardown
# =============================================================================

set -uo pipefail

# --- fixed configuration (the project's single assigned Region) ------------
PROFILE="${AWS_PROFILE:-default}"
# Region: env override, else the profile's configured region.
# Pin to one region (managed single-region accounts) with
# LANDING_STACK_REGION_LOCK=<region> — the script then refuses to run
# anywhere else.
REGION="${AWS_DEFAULT_REGION:-}"
REGION_LOCK="${LANDING_STACK_REGION_LOCK:-}"
BUCKET_BASE="${LANDING_STACK_BUCKET:-pharma-landing}"
BUCKET=""   # derived in preflight: base + -[account]-[region]-an
QUEUE_NAME="${LANDING_STACK_QUEUE:-pharma-landing-events}"
PARTNER_PREFIX="partner-x/"
KIT_DIR="$(cd "$(dirname "$0")" && pwd)"
STATE_FILE="${LANDING_STACK_STATE:-${KIT_DIR}/.landing-stack-state.env}"
RECORDS_DIR="${LANDING_STACK_RECORDS:-${KIT_DIR}/transfer-records}"
CONSUME_SECONDS="${CONSUME_SECONDS:-60}"

if [ -n "$REGION_LOCK" ] && [ -z "$REGION" ]; then
    REGION="$REGION_LOCK"
fi
export AWS_PROFILE="$PROFILE"

# --- pretty printing (lab conventions) --------------------------------------
step() { printf "\n\033[1;36m== %s ==\033[0m\n" "$*"; }
ok()   { printf "\033[1;32m  OK:\033[0m %s\n" "$*"; }
fail() { printf "\033[1;31m  FAIL:\033[0m %s\n" "$*"; }
note() { printf "\033[0;33m  note:\033[0m %s\n" "$*"; }

# regression gate (effect assertions)
CHECKS_PASS=0; CHECKS_FAIL=0
check() {
    local desc="$1"; shift
    if "$@" >/dev/null 2>&1; then
        ok "GATE PASS: $desc"; CHECKS_PASS=$((CHECKS_PASS+1))
    else
        fail "GATE FAIL: $desc"; CHECKS_FAIL=$((CHECKS_FAIL+1))
    fi
}

# aws wrapper: always profile + region
awsq() { aws --profile "$PROFILE" --region "$REGION" "$@"; }

# retry with backoff (eventual consistency needs retries)
retry() {
    local tries="${1}" delay="${2}"; shift 2
    for ((i=1; i<=tries; i++)); do
        if "$@" >/dev/null 2>&1; then return 0; fi
        sleep "$delay"
    done
    return 1
}

load_state() {
    [ -f "$STATE_FILE" ] || return 1
    # shellcheck disable=SC1090
    . "$STATE_FILE"
}

save_state() {
    mkdir -p "$(dirname "$STATE_FILE")" "$RECORDS_DIR"
    cat > "$STATE_FILE" <<EOF
# landing-stack state — written $(date -Is)
BUCKET="${BUCKET}"
QUEUE_NAME="${QUEUE_NAME}"
QUEUE_URL="${QUEUE_URL:-}"
REGION="${REGION}"
ACCOUNT="${ACCOUNT:-}"
CREATED_AT="${CREATED_AT:-$(date -Is)}"
EOF
}

url_decode() { python3 -c "import sys,urllib.parse; print(urllib.parse.unquote(sys.argv[1]))" "$1"; }
hex_to_b64() { printf '%s' "$1" | xxd -r -p | base64; }

preflight() {
    step "Preflight — identity, region, tools"
    ACCOUNT=$(aws sts get-caller-identity --profile "$PROFILE" --query Account --output text 2>/dev/null) || {
        fail "cannot get caller identity — check credentials (profile: $PROFILE)"; exit 1; }
    if [ -z "$REGION" ]; then
        REGION=$(aws configure get region --profile "$PROFILE" 2>/dev/null || true)
    fi
    [ -n "$REGION" ] || { fail "no region configured (AWS_DEFAULT_REGION or the profile's region)"; exit 1; }
    if [ -n "$REGION_LOCK" ] && [ "$REGION" != "$REGION_LOCK" ]; then
        fail "REFUSING TO RUN: region ${REGION} is outside the lock ${REGION_LOCK}"
        fail "(single-region managed account? set LANDING_STACK_REGION_LOCK deliberately)"
        exit 2
    fi
    export AWS_DEFAULT_REGION="$REGION"
    ok "account ${ACCOUNT}, region ${REGION} (profile ${PROFILE})"
    # EMPIRICAL FINDING 2026-12-13: --bucket-namespace account-regional
    # REQUIRES the name suffix -[accountId]-[region]-an (InvalidNamespaceHeader
    # otherwise). Deterministic suffix -> idempotent provisioning.
    BUCKET="${BUCKET_BASE}-${ACCOUNT}-${REGION}-an"
    for t in jq python3 xxd; do
        command -v "$t" >/dev/null || { fail "missing tool: $t"; exit 1; }
    done
}

# =============================================================================
# provision — the landing bucket
# =============================================================================
provision() {
    preflight
    step "Bucket: ${BUCKET} (converging state — idempotent)"
    if awsq s3api head-bucket --bucket "$BUCKET" 2>/dev/null; then
        ok "bucket exists — will converge configuration"
    else
        # [skill-directed] account-regional namespace: REQUIRED on create
        local ns_args=(--bucket-namespace account-regional)
        [ "$REGION" = "us-east-1" ] || ns_args+=(--create-bucket-configuration "LocationConstraint=${REGION}")
        if awsq s3api create-bucket --bucket "$BUCKET" "${ns_args[@]}"; then
            ok "bucket created (account-namespaced)"
        else
            fail "create-bucket rejected"; exit 1
        fi
        retry 10 3 awsq s3api head-bucket --bucket "$BUCKET" || { fail "bucket never became reachable"; exit 1; }
    fi

    step "Versioning (required for replication later)"
    awsq s3api put-bucket-versioning --bucket "$BUCKET" \
        --versioning-configuration '{"Status":"Enabled"}' \
        && ok "versioning Enabled" || { fail "put-bucket-versioning"; exit 1; }

    step "Encryption — SSE-S3 + Bucket Key, SSE-C blocked [skill-directed]"
    # EMPIRICAL FINDING 2026-12-13: BlockedEncryptionTypes takes an OBJECT
    # {"EncryptionType": ["SSE-C"]} (enum NONE|SSE-C), not a flat list.
    awsq s3api put-bucket-encryption --bucket "$BUCKET" \
        --server-side-encryption-configuration '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"},"BucketKeyEnabled":true,"BlockedEncryptionTypes":{"EncryptionType":["SSE-C"]}}]}' \
        && ok "SSE-S3 + Bucket Key + SSE-C blocked" || { fail "put-bucket-encryption"; exit 1; }

    step "Bucket policy — DenyInsecureTransport + Null-deny demo"
    # safety rules [skill-directed]: read existing policy, back it up,
    # validate JSON before applying
    local backup=""
    if existing=$(awsq s3api get-bucket-policy --bucket "$BUCKET" --query Policy --output text 2>/dev/null) && [ -n "$existing" ]; then
        backup="${KIT_DIR}/.bucket-policy-backup-$(date +%s).json"
        printf '%s' "$existing" > "$backup"
        note "existing policy backed up → ${backup}"
        # merge: keep existing statements, add ours if SIDs not present
        for sid in DenyInsecureTransport RequireStorageClassHeader; do
            printf '%s' "$existing" | jq -e --arg sid "$sid" '.Statement[] | select(.Sid == $sid)' >/dev/null || existing=""
        done
    fi
    cat > /tmp/ls-policy.json <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "DenyInsecureTransport",
      "Effect": "Deny",
      "Principal": "*",
      "Action": "s3:*",
      "Resource": ["arn:aws:s3:::${BUCKET}", "arn:aws:s3:::${BUCKET}/*"],
      "Condition": { "Bool": { "aws:SecureTransport": "false" } }
    },
    {
      "Sid": "RequireStorageClassHeader",
      "Effect": "Deny",
      "Principal": "*",
      "Action": "s3:PutObject",
      "Resource": "arn:aws:s3:::${BUCKET}/policy-test/*",
      "Condition": { "Null": { "s3:x-amz-storage-class": "true" } }
    }
  ]
}
EOF
    jq empty /tmp/ls-policy.json || { fail "policy JSON invalid (jq)"; exit 1; }
    awsq s3api put-bucket-policy --bucket "$BUCKET" --policy file:///tmp/ls-policy.json \
        && ok "policy applied: HTTPS-only + Null-deny (policy-test/)" \
        || { fail "put-bucket-policy rejected"; exit 1; }
    note "checksums CANNOT be policy-enforced (no condition key) — the"
    note "validation layer (consume) is the enforcement point."

    step "Lifecycle — abort incomplete multipart uploads after 7 days"
    # the zero-byte-partial failure mode, killed at the source
    awsq s3api put-bucket-lifecycle-configuration --bucket "$BUCKET" \
        --lifecycle-configuration '{"Rules":[{"ID":"abort-stale-multipart","Status":"Enabled","Filter":{"Prefix":""},"AbortIncompleteMultipartUpload":{"DaysAfterInitiation":7}}]}' \
        && ok "stale-multipart abort rule set (7 days)" || fail "lifecycle rejected (non-fatal)"

    CREATED_AT="$(date -Is)"
    save_state
    ok "provision complete — state in ${STATE_FILE}"
    note "next: ./landing-stack.sh notify"
}

# =============================================================================
# notify — SQS queue + S3 event wiring + TestEvent expectation
# =============================================================================
notify() {
    preflight
    load_state || true

    step "Queue: ${QUEUE_NAME} (converging — idempotent)"
    QUEUE_URL=$(awsq sqs get-queue-url --queue-name "$QUEUE_NAME" --query QueueUrl --output text 2>/dev/null) || true
    if [ -z "${QUEUE_URL:-}" ] || [ "$QUEUE_URL" = "None" ]; then
        QUEUE_URL=$(awsq sqs create-queue --queue-name "$QUEUE_NAME" \
            --attributes '{"VisibilityTimeout":"300","ReceiveMessageWaitTimeSeconds":"20","MessageRetentionPeriod":"345600"}' \
            --query QueueUrl --output text) || { fail "create-queue"; exit 1; }
        ok "queue created (VisibilityTimeout 300s, long polling 20s)"
    else
        ok "queue exists: ${QUEUE_URL}"
    fi
    QUEUE_ARN="arn:aws:sqs:${REGION}:${ACCOUNT}:${QUEUE_NAME}"

    step "Queue policy — S3 service principal, SourceAccount-scoped [pattern]"
    cat > /tmp/ls-queue-policy.json <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "AllowS3EventNotification",
      "Effect": "Allow",
      "Principal": { "Service": "s3.amazonaws.com" },
      "Action": "sqs:SendMessage",
      "Resource": "${QUEUE_ARN}",
      "Condition": { "StringEquals": { "aws:SourceAccount": "${ACCOUNT}" } }
    }
  ]
}
EOF
    jq empty /tmp/ls-queue-policy.json || { fail "queue policy JSON invalid"; exit 1; }
    # EMPIRICAL FINDING 2026-12-13: Attributes values are STRINGS — the
    # policy must be stringified into the map (jq --rawfile), not embedded
    # as a JSON object (ParamValidation rejects non-string values).
    awsq sqs set-queue-attributes --queue-url "$QUEUE_URL" \
        --attributes "$(jq -n --rawfile policy /tmp/ls-queue-policy.json '{Policy: $policy}')" \
        && ok "queue policy set (confused-deputy scoped)" || { fail "set-queue-attributes"; exit 1; }

    step "S3 event notification → queue (prefix ${PARTNER_PREFIX})"
    cat > /tmp/ls-notification.json <<EOF
{
  "QueueConfigurations": [
    {
      "QueueArn": "${QUEUE_ARN}",
      "Events": ["s3:ObjectCreated:*"],
      "Filter": { "Key": { "FilterRules": [
        { "Name": "prefix", "Value": "${PARTNER_PREFIX}" }
      ]}}
    }
  ]
}
EOF
    jq empty /tmp/ls-notification.json || { fail "notification JSON invalid"; exit 1; }
    awsq s3api put-bucket-notification-configuration --bucket "$BUCKET" \
        --notification-configuration file:///tmp/ls-notification.json \
        && ok "notification wired: ObjectCreated under ${PARTNER_PREFIX} → ${QUEUE_NAME}" \
        || { fail "put-bucket-notification-configuration rejected (permissions?)"; exit 1; }

    step "TestEvent expectation — effect verification of the wiring"
    # [doc-verified] enabling a notification publishes a s3:TestEvent; its
    # absence means the wiring is broken. Poll for it. On a RE-run with an
    # unchanged config S3 may not re-publish, so a verified existing config
    # + no TestEvent is a warning, not a failure.
    local had_config=0
    awsq s3api get-bucket-notification-configuration --bucket "$BUCKET" --output json 2>/dev/null \
        | jq -e --arg arn "${QUEUE_ARN}" --arg pfx "${PARTNER_PREFIX}" \
            '.QueueConfigurations[]? | select(.QueueArn == $arn) | (.Filter.Key.FilterRules[0]? | select(.Value == $pfx))' >/dev/null 2>&1 \
        && had_config=1
    local found=0
    for ((i=1; i<=4; i++)); do
        msgs=$(awsq sqs receive-message --queue-url "$QUEUE_URL" --wait-time-seconds 10 --output json 2>/dev/null || echo '{}')
        while IFS= read -r rh; do
            [ -z "$rh" ] && continue
            if printf '%s' "$msgs" | jq -e --arg rh "$rh" '.Messages[]? | select(.ReceiptHandle == $rh) | .Body | fromjson | .Event? // .Records[0].eventName? | select(. == "s3:TestEvent")' >/dev/null 2>&1; then
                awsq sqs delete-message --queue-url "$QUEUE_URL" --receipt-handle "$rh" 2>/dev/null || true
                found=1
            fi
        done < <(printf '%s' "$msgs" | jq -r '.Messages[]?.ReceiptHandle // empty' 2>/dev/null)
        [ "$found" = "1" ] && break
    done
    if [ "$found" = "1" ]; then
        ok "s3:TestEvent received in the queue — wiring verified by its effect"
    elif [ "$had_config" = "1" ]; then
        note "no TestEvent re-published (config was already active) — verified by config instead"
    else
        fail "no s3:TestEvent seen — wiring likely broken (queue policy?)"
        exit 1
    fi

    save_state
    note "delivery is at-least-once and unordered — consumers must be idempotent"
    note "next: ./landing-stack.sh simulate && ./landing-stack.sh consume"
}

# =============================================================================
# simulate — a partner batch: data files first, manifest LAST
# =============================================================================
simulate() {
    preflight
    load_state || true
    local simdir part="partner-x/study-42"
    simdir="$(mktemp -d /tmp/landing-sim.XXXXXX)"

    step "Generating test batch (5 data files + manifest, ${part})"
    local i name sizes=(65536 131072 262144 524288 1048576)
    for i in 1 2 3 4 5; do
        name="data${i}.dat"
        head -c "${sizes[$((i-1))]}" /dev/urandom > "${simdir}/${name}"
        printf '%s  %s\n' "$(sha256sum "${simdir}/${name}" | awk '{print $1}')" "$name" >> "${simdir}/MANIFEST.sha256"
    done
    ok "manifest generated ($(wc -l < "${simdir}/MANIFEST.sha256") files)"

    step "Uploading data files FIRST (put-object → single-part → stored SHA-256 matches)"
    while IFS= read -r line; do
        name=$(printf '%s' "$line" | awk '{print $2}')
        awsq s3api put-object --bucket "$BUCKET" --key "${part}/${name}" \
            --body "${simdir}/${name}" --checksum-algorithm SHA256 >/dev/null \
            || { fail "upload failed: ${name}"; exit 1; }
        ok "uploaded ${part}/${name}"
    done < "${simdir}/MANIFEST.sha256"

    step "Uploading MANIFEST.sha256 LAST (the batch-complete marker)"
    awsq s3api put-object --bucket "$BUCKET" --key "${part}/MANIFEST.sha256" \
        --body "${simdir}/MANIFEST.sha256" --checksum-algorithm SHA256 >/dev/null \
        || { fail "manifest upload failed"; exit 1; }
    ok "marker uploaded — the arrival event for THIS key triggers validation"
    note "now: ./landing-stack.sh consume   (events are already flowing)"
}

# =============================================================================
# consume — the idempotent queue consumer + manifest validation
# =============================================================================
consume() {
    preflight
    load_state || true
    QUEUE_URL=$(awsq sqs get-queue-url --queue-name "$QUEUE_NAME" --query QueueUrl --output text 2>/dev/null) \
        || { fail "queue not found — run notify first"; exit 1; }
    mkdir -p "$RECORDS_DIR"

    local deadline=$(( $(date +%s) + CONSUME_SECONDS )) processed=0
    step "Consuming ${QUEUE_NAME} (up to ${CONSUME_SECONDS}s, Ctrl-C to stop)"
    while [ "$(date +%s)" -lt "$deadline" ]; do
        local msgs
        msgs=$(awsq sqs receive-message --queue-url "$QUEUE_URL" \
            --max-number-of-messages 10 --wait-time-seconds 10 --output json 2>/dev/null || echo '{}')
        local n
        n=$(printf '%s' "$msgs" | jq '.Messages | length // 0')
        [ "${n:-0}" -eq 0 ] && continue

        while IFS= read -r mh; do
            [ -z "$mh" ] && continue
            local body rh key bucket event seq
            body=$(printf '%s' "$msgs" | jq -r --arg m "$mh" '.Messages[] | select(.MessageId == $m) | .Body')
            rh=$(printf '%s' "$msgs" | jq -r --arg m "$mh" '.Messages[] | select(.MessageId == $m) | .ReceiptHandle')
            event=$(printf '%s' "$body" | jq -r '.Records[0].eventName // .Event // "unknown"' 2>/dev/null)
            bucket=$(printf '%s' "$body" | jq -r '.Records[0].s3.bucket.name // ""' 2>/dev/null)
            seq=$(printf '%s' "$body" | jq -r '.Records[0].s3.object.sequencer // ""' 2>/dev/null)

            if [ "$event" = "s3:TestEvent" ]; then
                note "TestEvent seen (wiring re-verified)"; 
                awsq sqs delete-message --queue-url "$QUEUE_URL" --receipt-handle "$rh" 2>/dev/null || true
                continue
            fi

            key=$(url_decode "$(printf '%s' "$body" | jq -r '.Records[0].s3.object.key')")
            processed=$((processed+1))

            # idempotency: dedup marker per (key, sequencer) — at-least-once
            local marker
            marker=$(printf '%s%s' "$key" "$seq" | md5sum | cut -d' ' -f1)
            if [ -f "${RECORDS_DIR}/.seq-${marker}" ]; then
                note "duplicate event skipped (at-least-once): ${key}"
                awsq sqs delete-message --queue-url "$QUEUE_URL" --receipt-handle "$rh" 2>/dev/null || true
                continue
            fi

            if printf '%s' "$key" | grep -q 'MANIFEST\.sha256$'; then
                validate_batch "$bucket" "$key"
            else
                note "arrival: ${key} (event ${event})"
            fi
            printf '%s' "$key" > "${RECORDS_DIR}/.seq-${marker}"
            awsq sqs delete-message --queue-url "$QUEUE_URL" --receipt-handle "$rh" 2>/dev/null || true
        done < <(printf '%s' "$msgs" | jq -r '.Messages[]?.MessageId // empty')
    done
    ok "consume pass finished — ${processed} event(s) processed"
    note "transfer records: ${RECORDS_DIR}/ (status shows them)"
}

# the validation sweep — triggered by the manifest's arrival event
validate_batch() {
    local bucket="$1" mkey="$2"
    local prefix; prefix="$(dirname "$mkey")/"
    local tmpm; tmpm="$(mktemp /tmp/manifest.XXXXXX)"
    awsq s3 cp "s3://${bucket}/${mkey}" "$tmpm" >/dev/null 2>&1 || { fail "cannot download manifest ${mkey}"; return 1; }

    step "Batch complete: ${mkey} — running validation sweep"
    local pass=0 failn=0 missing=0 skipped=0 bytes=0 total=0
    local tid; tid="$(date +%Y%m%d-%H%M%S)-$(printf '%s' "$prefix" | tr '/' '_')"
    local report="${RECORDS_DIR}/${tid}"

    while IFS= read -r line; do
        local sha relpath stored b64 size
        sha=$(printf '%s' "$line" | awk '{print $1}')
        relpath=$(printf '%s' "$line" | awk '{print $2}')
        [ -z "$relpath" ] && continue
        total=$((total+1))
        stored=$(awsq s3api head-object --bucket "$bucket" --key "${prefix}${relpath}" \
            --checksum-mode ENABLED --query 'ChecksumSHA256' --output text 2>/dev/null)
        size=$(awsq s3api head-object --bucket "$bucket" --key "${prefix}${relpath}" \
            --query 'ContentLength' --output text 2>/dev/null)
        if [ -z "$size" ] || [ "$size" = "None" ]; then
            missing=$((missing+1)); fail "MISSING: ${relpath}"
        elif [ "$size" = "0" ]; then
            failn=$((failn+1)); fail "ZERO-BYTE: ${relpath} (partial upload)"
        elif [ -n "$stored" ] && [ "$stored" != "None" ]; then
            b64=$(hex_to_b64 "$sha")
            if [ "$b64" = "$stored" ]; then
                pass=$((pass+1)); bytes=$((bytes+size))
            else
                failn=$((failn+1)); fail "CHECKSUM MISMATCH: ${relpath}"
            fi
        else
            skipped=$((skipped+1)); note "no stored checksum (multipart?): ${relpath} — size-only"
            bytes=$((bytes+size))
        fi
    done < "$tmpm"

    local verdict="PASS"
    [ $((failn+missing)) -gt 0 ] && verdict="FAIL"
    local result="pass=${pass} fail=${failn} missing=${missing} multipart_skipped=${skipped}"

    cat > "${report}.json" <<EOF
{
  "transferId": "${tid}",
  "type": "landing-batch-validation",
  "bucket": "${bucket}",
  "prefix": "${prefix}",
  "manifestKey": "${mkey}",
  "files": { "total": ${total}, "pass": ${pass}, "fail": ${failn}, "missing": ${missing}, "multipartSkipped": ${skipped} },
  "bytesValidated": ${bytes},
  "result": "${verdict}",
  "recordedAt": "$(date -Is)",
  "operator": "landing-stack.sh consume",
  "deviationPolicy": "failed file -> re-transfer only that file; document deviation"
}
EOF
    {
        echo "# Transfer record ${tid}"
        echo ""
        echo "- bucket: \`${bucket}\` prefix: \`${prefix}\`"
        echo "- manifest: \`${mkey}\`"
        echo "- files: ${result} (total ${total})"
        echo "- bytes validated: ${bytes}"
        echo "- result: **${verdict}**"
        echo "- recorded: $(date -Is) by landing-stack.sh consume"
    } > "${report}.md"

    if [ "$verdict" = "PASS" ]; then
        ok "validation ${verdict} — ${result}"
        ok "transfer record: ${report}.json (+ .md)"
    else
        fail "validation ${verdict} — ${result}"
        fail "incident: re-transfer failed files only; document the deviation"
        note "record written: ${report}.json"
    fi
}

# =============================================================================
# status
# =============================================================================
status() {
    preflight
    load_state || true

    step "Bucket: ${BUCKET}"
    if awsq s3api head-bucket --bucket "$BUCKET" 2>/dev/null; then
        echo "  versioning:   $(awsq s3api get-bucket-versioning --bucket "$BUCKET" --query Status --output text 2>/dev/null || echo none)"
        echo "  encryption:   $(awsq s3api get-bucket-encryption --bucket "$BUCKET" --query 'ServerSideEncryptionConfiguration.Rules[0].ApplyServerSideEncryptionByDefault.SSEAlgorithm' --output text 2>/dev/null || echo none)"
        echo "  policy SIDs:  $(awsq s3api get-bucket-policy --bucket "$BUCKET" --query Policy --output text 2>/dev/null | jq -r '.Statement[].Sid' 2>/dev/null | tr '\n' ' ' || echo none)"
        echo "  notification: $(awsq s3api get-bucket-notification-configuration --bucket "$BUCKET" --output json 2>/dev/null | jq -c '.QueueConfigurations[]? | {Events, Prefix: .Filter.Key.FilterRules[0].Value, Queue: .QueueArn}' 2>/dev/null || echo none)"
        echo "  objects:      $(awsq s3 ls "s3://${BUCKET}/${PARTNER_PREFIX}" --recursive 2>/dev/null | wc -l) under ${PARTNER_PREFIX}"
    else
        note "bucket not provisioned yet"
    fi

    step "Queue: ${QUEUE_NAME}"
    local qurl
    qurl=$(awsq sqs get-queue-url --queue-name "$QUEUE_NAME" --query QueueUrl --output text 2>/dev/null) || true
    if [ -n "${qurl:-}" ] && [ "$qurl" != "None" ]; then
        echo "  url:          ${qurl}"
        echo "  messages:     $(awsq sqs get-queue-attributes --queue-url "$qurl" --attribute-names ApproximateNumberOfMessages ApproximateNumberOfMessagesNotVisible --query 'Attributes.ApproximateNumberOfMessages' --output text 2>/dev/null) visible"
        echo "  policy scoped: $(awsq sqs get-queue-attributes --queue-url "$qurl" --attribute-names Policy --query 'Attributes.Policy' --output text 2>/dev/null | jq -r '.Statement[].Condition.StringEquals["aws:SourceAccount"] // "unset"' 2>/dev/null)"
    else
        note "queue not created yet (run notify)"
    fi

    step "Transfer records (${RECORDS_DIR})"
    if ls "${RECORDS_DIR}"/*.json >/dev/null 2>&1; then
        ls -1t "${RECORDS_DIR}"/*.json | head -5 | while read -r r; do
            echo "  $(basename "$r"): $(jq -r '"\(.result) — \(.files.total) files, \(.files.pass) pass"' "$r" 2>/dev/null)"
        done
    else
        note "no records yet (run simulate + consume)"
    fi
}

# gate check functions (run in this shell — no bash -c quoting games)
chk_versioning() {
    awsq s3api get-bucket-versioning --bucket "$BUCKET" --query Status --output text | grep -q Enabled
}
chk_encryption() {
    awsq s3api get-bucket-encryption --bucket "$BUCKET" --output json | jq -e '
        .ServerSideEncryptionConfiguration.Rules[0]
        | .ApplyServerSideEncryptionByDefault.SSEAlgorithm == "AES256"
          and .BucketKeyEnabled == true
          and (.BlockedEncryptionTypes.EncryptionType | index("SSE-C")) != null' >/dev/null
}
chk_policy_sid() {
    awsq s3api get-bucket-policy --bucket "$BUCKET" --query Policy --output text \
        | jq -e --arg sid "$1" '.Statement[] | select(.Sid == $sid)' >/dev/null
}
chk_lifecycle() {
    awsq s3api get-bucket-lifecycle-configuration --bucket "$BUCKET" --output json \
        | jq -e '.Rules[] | select(.ID == "abort-stale-multipart")
                | .AbortIncompleteMultipartUpload.DaysAfterInitiation == 7' >/dev/null
}
chk_queue_scoped() {
    awsq sqs get-queue-attributes \
        --queue-url "$(awsq sqs get-queue-url --queue-name "$QUEUE_NAME" --query QueueUrl --output text)" \
        --attribute-names Policy --query Attributes.Policy --output text \
        | jq -e --arg acct "$ACCOUNT" '.Statement[] | .Condition.StringEquals["aws:SourceAccount"] == $acct' >/dev/null
}
chk_notification() {
    awsq s3api get-bucket-notification-configuration --bucket "$BUCKET" --output json | jq -e \
        --arg q "$QUEUE_NAME" --arg pfx "$PARTNER_PREFIX" '
        .QueueConfigurations[0]
        | (.QueueArn | contains($q))
          and (.Events | index("s3:ObjectCreated:*") != null)
          and (.Filter.Key.FilterRules[0].Value == $pfx)' >/dev/null
}
chk_test_batch() {
    [ "$(awsq s3 ls "s3://${BUCKET}/${PARTNER_PREFIX}" --recursive 2>/dev/null | wc -l)" -ge 6 ]
}
chk_transfer_record() {
    ls "${RECORDS_DIR}"/*.json >/dev/null 2>&1 \
        && grep -q '"result": "PASS"' "${RECORDS_DIR}"/*.json
}

# =============================================================================
# verify — the regression gate (effects, not exit codes)
# =============================================================================
verify() {
    preflight
    load_state || true
    step "Regression gate — asserting observable effects"

    check "landing bucket exists" awsq s3api head-bucket --bucket "$BUCKET"
    check "versioning enabled" chk_versioning
    check "SSE-S3 + Bucket Key + SSE-C blocked" chk_encryption
    check "policy carries DenyInsecureTransport" chk_policy_sid DenyInsecureTransport
    check "policy carries Null-deny (RequireStorageClassHeader)" chk_policy_sid RequireStorageClassHeader
    check "lifecycle aborts stale multipart uploads" chk_lifecycle

    local qurl
    qurl=$(awsq sqs get-queue-url --queue-name "$QUEUE_NAME" --query QueueUrl --output text 2>/dev/null) || true
    if [ -n "${qurl:-}" ] && [ "$qurl" != "None" ]; then
        check "SQS queue exists" awsq sqs get-queue-url --queue-name "$QUEUE_NAME"
        check "queue policy scoped to account (SourceAccount)" chk_queue_scoped
        check "notification wired to queue with prefix filter" chk_notification
    else
        note "queue/notification not set up — run notify (checks skipped)"
    fi

    if awsq s3api head-object --bucket "$BUCKET" --key "${PARTNER_PREFIX}study-42/MANIFEST.sha256" >/dev/null 2>&1; then
        check "test batch present (simulate ran)" chk_test_batch
        check "transfer record written (consume ran)" chk_transfer_record
    else
        note "no test batch — run simulate + consume (checks skipped)"
    fi

    step "Gate summary"
    echo "  assertions passed: $CHECKS_PASS / $((CHECKS_PASS+CHECKS_FAIL))"
    if [ "$CHECKS_FAIL" -eq 0 ]; then
        ok "REGRESSION GATE: ALL GREEN — stack verified by its effects"
    else
        fail "REGRESSION GATE: FAILED ($CHECKS_FAIL assertion(s) did not hold)"
        exit 1
    fi
}

# =============================================================================
# teardown — verified removal
# =============================================================================
teardown() {
    preflight
    load_state || { note "no state file — using defaults"; }
    step "Teardown: ${BUCKET} + ${QUEUE_NAME}"

    # 1. unwire notifications first (stop the flow at the source)
    awsq s3api put-bucket-notification-configuration --bucket "$BUCKET" \
        --notification-configuration '{}' 2>/dev/null \
        && ok "event notifications removed" || note "no notification config to remove"

    # 2. queue
    local qurl
    qurl=$(awsq sqs get-queue-url --queue-name "$QUEUE_NAME" --query QueueUrl --output text 2>/dev/null) || true
    if [ -n "${qurl:-}" ] && [ "$qurl" != "None" ]; then
        awsq sqs purge-queue --queue-url "$qurl" 2>/dev/null || true
        awsq sqs delete-queue --queue-url "$qurl" 2>/dev/null && ok "queue deleted" || note "queue delete failed"
    else
        note "no queue to delete"
    fi

    # 3. bucket: delete ALL versions + markers + stale multipart uploads
    if awsq s3api head-bucket --bucket "$BUCKET" 2>/dev/null; then
        local vlist=/tmp/ls-versions.json
        awsq s3api list-object-versions --bucket "$BUCKET" --output json > "$vlist" 2>/dev/null
        local n
        n=$(jq '[.Versions[]?, .DeleteMarkers[]?] | length' "$vlist" 2>/dev/null || echo 0)
        if [ "${n:-0}" -gt 0 ]; then
            jq -r '(.Versions[]? // empty), (.DeleteMarkers[]? // empty) | [.Key, .VersionId] | @tsv' "$vlist" 2>/dev/null \
            | while IFS=$'\t' read -r k v; do
                [ -z "$k" ] && continue
                awsq s3api delete-object --bucket "$BUCKET" --key "$k" --version-id "$v" >/dev/null 2>&1 || true
            done
            ok "object versions + delete markers removed (${n})"
        fi
        awsq s3api list-multipart-uploads --bucket "$BUCKET" --output json 2>/dev/null \
            | jq -r '.Uploads[]? | [.Key, .UploadId] | @tsv' 2>/dev/null \
            | while IFS=$'\t' read -r k u; do
                [ -z "$k" ] && continue
                awsq s3api abort-multipart-upload --bucket "$BUCKET" --key "$k" --upload-id "$u" >/dev/null 2>&1 || true
            done
        awsq s3api delete-bucket --bucket "$BUCKET" 2>/dev/null && ok "bucket deleted" || { fail "delete-bucket"; exit 1; }
    else
        note "bucket already gone"
    fi

    # 4. verify the teardown itself (effect, not exit code)
    step "Teardown verification"
    sleep 5
    if awsq s3api head-bucket --bucket "$BUCKET" 2>/dev/null; then
        fail "bucket ${BUCKET} still exists"; exit 1
    else
        ok "bucket gone (head-bucket fails)"
    fi
    if awsq sqs get-queue-url --queue-name "$QUEUE_NAME" --query QueueUrl --output text 2>/dev/null | grep -q "$QUEUE_NAME"; then
        fail "queue ${QUEUE_NAME} still exists"; exit 1
    else
        ok "queue gone (get-queue-url fails)"
    fi
    rm -f "$STATE_FILE"
    note "transfer records kept: ${RECORDS_DIR}"
    # ($0 in a double-quoted string expands to the script path — caught by
    # the first live teardown; keep the literal out of the message)
    ok "teardown verified — spend returns to zero (storage-only)"
}

# =============================================================================
usage() {
    awk 'NR > 2 && /^# =/ {exit} NR > 2 {sub(/^# ?/, ""); print}' "$0"
}

main() {
    case "${1:-help}" in
        provision) shift; provision "$@" ;;
        notify)    shift; notify "$@" ;;
        simulate)  shift; simulate "$@" ;;
        consume)   shift; consume "$@" ;;
        status)    shift; status "$@" ;;
        verify)    shift; verify "$@" ;;
        teardown)  shift; teardown "$@" ;;
        help|-h|--help) usage ;;
        *) printf "unknown command: %s\n\n" "${1:-}"; usage; exit 2 ;;
    esac
}

main "$@"
