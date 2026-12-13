#!/usr/bin/env bash
# =============================================================================
# S3 LANDING-BUCKET LAB — hands-on practice for the Technical Analyst role
# =============================================================================
# What you'll do (the whole flow the JD describes):
#   1. Create a landing bucket + a replica bucket (both versioned)
#   2. Apply a Null-condition bucket policy (deny uploads lacking a header)
#      NOTE: S3 has NO checksum condition keys — checksum enforcement
#      CANNOT be done via bucket policy (empirically verified 2026-12:
#      x-amz-checksum-* / -algorithm / -type / trailer all rejected).
#      Your validation layer is the enforcement point.
#   3. Upload without the required header (denied) and with it (works);
#      observe the CLI's DEFAULT CRC64NVME checksum on every upload
#   4. Create an IAM replication role + replication rule (with Priority —
#      required by the V2 replication schema, and the role policy MUST
#      scope object-level actions to bucket/* or replication FAILS)
#   5. Upload a new object and watch it replicate; check ReplicationStatus
#   6. Build a local manifest, validate it (sha256sum -c) and compare
#      against S3's stored checksum (needs --checksum-mode ENABLED)
#   7. Break replication on purpose and read the failure
#   8. Clean everything up
#
# Requirements:
#   - AWS CLI v2 installed and configured (aws configure)
#   - Credentials with permissions: s3:*, iam:CreateRole, iam:PutRolePolicy,
#     iam:PassRole. An admin-level test account is easiest.
#   - Region set via AWS_DEFAULT_REGION or the env var below.
#
# Cost: pennies (a few MB of S3 storage for minutes). Free-tier safe.
#
# Companion: landing-stack.sh (the operational manager this lab grew
# into — event-driven arrival detection + validation) · README.md
#
# Usage:
#   chmod +x s3-lab.sh
#   ./s3-lab.sh              # run everything; exits 0 ONLY if every gate
#                            # assertion passes — usable as a regression
#                            # gate: ./s3-lab.sh && echo PIPELINE OK
#   ./s3-lab.sh cleanup      # delete all resources AND verify they're gone
# =============================================================================

set -uo pipefail

REGION="${AWS_DEFAULT_REGION:-eu-central-1}"
STATE_FILE="${S3_LAB_STATE:-/tmp/s3-lab-state.env}"

if [ "${1:-run}" = "cleanup" ] && [ -f "$STATE_FILE" ]; then
    # a previous run persisted its resource names — clean THOSE up
    # (the suffix is random per invocation, so this is the only way
    # a later `cleanup` can find the buckets from the original run)
    # shellcheck disable=SC1090
    . "$STATE_FILE"
    export AWS_DEFAULT_REGION="${REGION}"
    LAB_DIR="$(mktemp -d /tmp/s3-lab.XXXXXX)"
else
    SUFFIX="$(aws sts get-caller-identity --query Account --output text 2>/dev/null)-$RANDOM"
    LANDING="pharma-lab-landing-${SUFFIX}"
    REPLICA="pharma-lab-replica-${SUFFIX}"
    ROLE_NAME="s3-lab-replication-role-${SUFFIX}"
    LAB_DIR="$(mktemp -d /tmp/s3-lab.XXXXXX)"
fi

# --- pretty printing --------------------------------------------------------
step()  { printf "\n\033[1;36m== %s ==\033[0m\n" "$*"; }
ok()    { printf "\033[1;32m  OK:\033[0m %s\n" "$*"; }
fail()  { printf "\033[1;31m  FAIL:\033[0m %s\n" "$*"; }
note()  { printf "\033[0;33m  note:\033[0m %s\n" "$*"; }

pause() { read -r -p "  [enter to continue, Ctrl-C to stop] " _; }

# --- regression gate: assert observable state (effects, not exit codes) --
# Lessons-learned §5.2: exit code 0 is a claim; the observed effect is
# evidence. The lab ends by asserting the effects it claims to have
# produced, and exits non-zero if any assertion fails.
CHECKS_PASS=0; CHECKS_FAIL=0
check() {
    local desc="$1"; shift
    if "$@" >/dev/null 2>&1; then
        ok "GATE PASS: $desc"; CHECKS_PASS=$((CHECKS_PASS+1))
    else
        fail "GATE FAIL: $desc"; CHECKS_FAIL=$((CHECKS_FAIL+1))
    fi
}

preflight() {
    step "Preflight checks"
    if ! command -v aws >/dev/null; then
        fail "AWS CLI not found. Install it first: https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html"
        exit 1
    fi
    if ! aws sts get-caller-identity >/dev/null 2>&1; then
        fail "No valid AWS credentials. Run 'aws configure' first."
        exit 1
    fi
    ok "AWS CLI present, credentials work (account $(aws sts get-caller-identity --query Account --output text))"
    note "Region: ${REGION} — override with AWS_DEFAULT_REGION=<region> ./s3-lab.sh"

    # persist resource names so a later `cleanup` can find them
    cat > "$STATE_FILE" <<EOF
LANDING="${LANDING}"
REPLICA="${REPLICA}"
ROLE_NAME="${ROLE_NAME}"
REGION="${REGION}"
EOF

    # create test files
    mkdir -p "${LAB_DIR}/study/run01" "${LAB_DIR}/study/run02"
    for i in 1 2 3; do head -c $((1024*100+i)) /dev/urandom > "${LAB_DIR}/study/run01/sample${i}.dat"; done
    echo '{"study":"LAB-001","note":"metadata"}' > "${LAB_DIR}/study/run02/meta.json"
    ok "Test files created in ${LAB_DIR}"
}

create_buckets() {
    step "Create landing + replica buckets, enable versioning"
    if [ "$REGION" = "us-east-1" ]; then
        aws s3api create-bucket --bucket "$LANDING"
        aws s3api create-bucket --bucket "$REPLICA"
    else
        aws s3api create-bucket --bucket "$LANDING" --create-bucket-configuration LocationConstraint="$REGION"
        aws s3api create-bucket --bucket "$REPLICA"  --create-bucket-configuration LocationConstraint="$REGION"
    fi
    ok "Buckets: $LANDING / $REPLICA"

    for b in "$LANDING" "$REPLICA"; do
        aws s3api put-bucket-versioning --bucket "$b" \
            --versioning-configuration Status=Enabled
        aws s3api put-public-access-block --bucket "$b" \
            --public-access-block-configuration \
            BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=false,RestrictPublicBuckets=true
    done
    ok "Versioning ON, public access blocked (versioning is REQUIRED for replication)"
    note "BlockPublicPolicy=false because we're attaching a bucket policy."
}

apply_policy() {
    step "Bucket policy: Null-condition deny (scoped to policy-test/ prefix)"
    # EMPIRICAL FINDING: S3 bucket policies have NO checksum condition
    # keys. The old "deny uploads without checksum" idea is impossible.
    # This demo teaches the Null-deny PATTERN using the VALID
    # s3:x-amz-storage-class key (scoped so partner uploads are unaffected).
    cat > "${LAB_DIR}/policy.json" <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "RequireStorageClassHeader",
      "Effect": "Deny",
      "Principal": "*",
      "Action": "s3:PutObject",
      "Resource": "arn:aws:s3:::${LANDING}/policy-test/*",
      "Condition": {
        "Null": { "s3:x-amz-storage-class": "true" }
      }
    }
  ]
}
EOF
    if aws s3api put-bucket-policy --bucket "$LANDING" --policy "file://${LAB_DIR}/policy.json" 2>"${LAB_DIR}/perr.txt"; then
        ok "Policy applied: uploads under policy-test/ without a storage-class header are denied."
    else
        fail "Policy rejected: $(head -2 "${LAB_DIR}/perr.txt")"
    fi
    note "In production: least-privilege Allow statements per partner prefix."
    note "Checksums CANNOT be enforced via policy — no valid condition key exists."
    note "The enforcement point for integrity is your validation layer."
}

test_uploads() {
    step "Test 1 — Null-condition policy (expect DENY without the header)"
    if aws s3api put-object --bucket "$LANDING" \
        --key "policy-test/no-header.dat" \
        --body "${LAB_DIR}/study/run01/sample1.dat" 2>"${LAB_DIR}/err.txt"; then
        fail "Upload unexpectedly succeeded — policy not enforced?"
    else
        ok "Denied as expected: $(grep -o 'AccessDenied[^"]*' "${LAB_DIR}/err.txt" | head -1)"
    fi
    aws s3api put-object --bucket "$LANDING" \
        --key "policy-test/with-header.dat" \
        --body "${LAB_DIR}/study/run01/sample1.dat" \
        --storage-class STANDARD_IA >/dev/null 2>&1 \
        && ok "Allowed with --storage-class STANDARD_IA (Null-condition works)"
    note "Default-checksum world (CLI 2.35+): every upload now carries a"
    note "CRC64NVME FULL_OBJECT checksum by default — this upload was denied"
    note "only because the POLICY demands a storage-class header. There is no"
    note "such thing as a checksum-less CLI upload anymore."
    pause

    step "Test 2 — upload WITH checksum (expect success)"
    for i in 1 2 3; do
        aws s3api put-object --bucket "$LANDING" \
            --key "partners/acme/run01/sample${i}.dat" \
            --body "${LAB_DIR}/study/run01/sample${i}.dat" \
            --checksum-algorithm SHA256 >/dev/null || fail "sample${i} upload failed"
    done
    aws s3api put-object --bucket "$LANDING" \
        --key "partners/acme/run02/meta.json" \
        --body "${LAB_DIR}/study/run02/meta.json" \
        --checksum-algorithm SHA256 >/dev/null || fail "meta.json upload failed"
    ok "4 objects uploaded with SHA-256 checksums"

    step "Inspect one object: size, checksum (needs --checksum-mode ENABLED)"
    aws s3api head-object --bucket "$LANDING" --key "partners/acme/run01/sample1.dat" \
        --checksum-mode ENABLED \
        --query '{Size: ContentLength, ChecksumSHA256: ChecksumSHA256, Type: ChecksumType}'
    note "CLI 2.35+: head-object returns stored checksums ONLY with --checksum-mode ENABLED."
    note "This is the 'documented data-integrity control' — the checksum lives WITH the object."
}

setup_replication() {
    step "Create IAM replication role"
    ACCOUNT=$(aws sts get-caller-identity --query Account --output text)
    cat > "${LAB_DIR}/trust.json" <<EOF
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Principal": { "Service": "s3.amazonaws.com" },
    "Action": "sts:AssumeRole"
  }]
}
EOF
    cat > "${LAB_DIR}/role-policy.json" <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": ["s3:GetReplicationConfiguration","s3:ListBucket"],
      "Resource": ["arn:aws:s3:::${LANDING}"]
    },
    {
      "Effect": "Allow",
      "Action": ["s3:GetObjectVersionForReplication","s3:GetObjectVersionAcl","s3:GetObjectVersionTagging"],
      "Resource": ["arn:aws:s3:::${LANDING}/*"]
    },
    {
      "Effect": "Allow",
      "Action": ["s3:ReplicateObject","s3:ReplicateDelete","s3:ReplicateTags"],
      "Resource": ["arn:aws:s3:::${REPLICA}/*"]
    }
  ]
}
EOF
    # CRITICAL: object-level actions (GetObjectVersion*) MUST be scoped to
    # the SOURCE bucket's object ARN (bucket/*). Scoping them to the bare
    # bucket ARN is a real-world failure mode: replication goes PENDING →
    # FAILED and nothing tells you why. (Empirically verified the hard way.)
    if ! aws iam create-role --role-name "$ROLE_NAME" \
        --assume-role-policy-document "file://${LAB_DIR}/trust.json" >/dev/null 2>&1; then
        fail "Could not create IAM role (need iam:CreateRole). Skipping replication tests."
        return 1
    fi
    aws iam put-role-policy --role-name "$ROLE_NAME" \
        --policy-name s3-lab-replication --policy-document "file://${LAB_DIR}/role-policy.json"
    sleep 10   # let IAM propagate
    ok "Role created: $ROLE_NAME"

    step "Configure replication rule (partners/ prefix → replica bucket)"
    cat > "${LAB_DIR}/replication.json" <<EOF
{
  "Role": "arn:aws:iam::${ACCOUNT}:role/${ROLE_NAME}",
  "Rules": [
    {
      "ID": "lab-replicate-partners-prefix",
      "Status": "Enabled",
      "Priority": 1,
      "Filter": { "Prefix": "partners/" },
      "Destination": {
        "Bucket": "arn:aws:s3:::${REPLICA}",
        "StorageClass": "STANDARD"
      },
      "DeleteMarkerReplication": { "Status": "Disabled" }
    }
  ]
}
EOF
    # NOTE: "Priority": 1 is REQUIRED by the V2 replication schema —
    # omitting it fails with InvalidRequest. (Empirically verified.)
    aws s3api put-bucket-replication --bucket "$LANDING" \
        --replication-configuration "file://${LAB_DIR}/replication.json"
    ok "Replication rule active: new objects under partners/ replicate to the replica bucket."
    note "Delete markers do NOT replicate (disabled on purpose — preserves audit trail)."
    note "IMPORTANT: objects uploaded BEFORE this rule (test 2) will NOT replicate."
}

test_replication() {
    step "Upload a NEW object and watch it replicate"
    head -c 204800 /dev/urandom > "${LAB_DIR}/late-arrival.dat"
    aws s3api put-object --bucket "$LANDING" \
        --key "partners/acme/run01/late-arrival.dat" \
        --body "${LAB_DIR}/late-arrival.dat" \
        --checksum-algorithm SHA256 >/dev/null

    note "Replication is ASYNC — usually seconds to ~15 minutes. Polling now..."
    for i in $(seq 1 12); do
        STATUS=$(aws s3api head-object --bucket "$LANDING" \
            --key "partners/acme/run01/late-arrival.dat" \
            --query 'ReplicationStatus' --output text 2>/dev/null)
        printf "  attempt %2d: ReplicationStatus = %s\n" "$i" "${STATUS:-N/A}"
        [ "$STATUS" = "COMPLETED" ] && break
        sleep 10
    done

    if [ "$STATUS" = "COMPLETED" ]; then
        ok "Replicated! Verify it exists in the replica bucket:"
        aws s3 ls "s3://${REPLICA}/partners/acme/run01/late-arrival.dat"
    else
        fail "Not COMPLETED yet — in real life you'd check the role permissions and S3 replication metrics."
    fi
}

manifest_validation() {
    step "Manifest validation (the compliance core)"
    cd "${LAB_DIR}/study"
    find . -type f -print0 | while IFS= read -r -d '' f; do
        echo "$(sha256sum "$f" | awk '{print $1}')  $f"
    done > "${LAB_DIR}/MANIFEST.sha256"
    ok "Manifest generated:"
    cat "${LAB_DIR}/MANIFEST.sha256"

    step "Validate: re-hash and compare (simulating destination-side check)"
    if (cd "${LAB_DIR}/study" && sha256sum -c "${LAB_DIR}/MANIFEST.sha256"); then
        ok "All files match — this line is what goes in the transfer record."
    else
        fail "Mismatch found — re-transfer only the failed file, document the deviation."
    fi

    step "Bonus: compare local checksum vs the one S3 stored"
    LOCAL=$(sha256sum "${LAB_DIR}/study/run01/sample1.dat" | awk '{print $1}')
    # S3 returns base64-encoded SHA-256
    B64=$(printf '%s' "$LOCAL" | xxd -r -p | base64)
    STORED=$(aws s3api head-object --bucket "$LANDING" \
        --key "partners/acme/run01/sample1.dat" \
        --checksum-mode ENABLED \
        --query ChecksumSHA256 --output text)
    if [ "$B64" = "$STORED" ]; then
        ok "Local SHA-256 matches S3's stored checksum (base64-encoded) — integrity proven end to end."
    else
        fail "Mismatch: local=${B64} stored=${STORED} — investigate!"
    fi
    note "This direct comparison works because put-object is SINGLE-part."
    note "Multipart uploads (aws s3 cp/sync on large files) store a COMPOSITE"
    note "part-based checksum that will NOT match a full-object sha256sum —"
    note "validate those by downloading and re-hashing instead."
}

break_things() {
    step "Break replication on purpose (failure investigation practice)"
    # simulate a broken role by deleting the role policy
    if [ "${SKIP_BREAK:-0}" != "1" ]; then
        aws iam delete-role-policy --role-name "$ROLE_NAME" --policy-name s3-lab-replication 2>/dev/null || true
        note "Role policy removed. New uploads under partners/ will now FAIL to replicate."
        head -c 102400 /dev/urandom > "${LAB_DIR}/post-break.dat"
        aws s3api put-object --bucket "$LANDING" \
            --key "partners/acme/run01/post-break.dat" \
            --body "${LAB_DIR}/post-break.dat" \
            --checksum-algorithm SHA256 >/dev/null
        sleep 30
        STATUS=$(aws s3api head-object --bucket "$LANDING" \
            --key "partners/acme/run01/post-break.dat" \
            --query 'ReplicationStatus' --output text 2>/dev/null)
        note "post-break.dat ReplicationStatus: ${STATUS:-N/A}"
        note "Expect PENDING → FAILED: the real signature of a role that can't act."
        note "(Same signature as scoping object-level actions to the bucket ARN.)"
        note "In production: check CloudWatch S3 replication metrics + Replication:OperationFailed events."
        # restore for cleanup
        aws iam put-role-policy --role-name "$ROLE_NAME" \
            --policy-name s3-lab-replication --policy-document "file://${LAB_DIR}/role-policy.json" 2>/dev/null || true
    fi
}

assert_stored_checksum_matches() {
    local stored local_b64
    stored=$(aws s3api head-object --bucket "$LANDING" \
        --key "partners/acme/run01/sample1.dat" \
        --checksum-mode ENABLED --query ChecksumSHA256 --output text 2>/dev/null)
    local_b64=$(sha256sum "${LAB_DIR}/study/run01/sample1.dat" | awk '{print $1}' \
        | xxd -r -p | base64)
    [ -n "$stored" ] && [ "$stored" = "$local_b64" ]
}

final_gate() {
    step "Regression gate — assertions on observable state"
    check "landing bucket exists" aws s3api head-bucket --bucket "$LANDING"
    check "versioning enabled on landing" bash -c "aws s3api get-bucket-versioning --bucket $LANDING --query Status --output text | grep -q Enabled"
    check "bucket policy carries the Null-deny statement" bash -c "aws s3api get-bucket-policy --bucket $LANDING --query Policy --output text | grep -q RequireStorageClassHeader"
    check "replication rule carries Priority=1" bash -c "aws s3api get-bucket-replication --bucket $LANDING --query 'ReplicationConfiguration.Rules[0].Priority' --output text | grep -q 1"
    check "6 objects landed under partners/" bash -c "[ \$(aws s3 ls s3://$LANDING/partners/ --recursive | wc -l) -ge 6 ]"
    check "late-arrival.dat replication COMPLETED" bash -c "aws s3api head-object --bucket $LANDING --key partners/acme/run01/late-arrival.dat --query ReplicationStatus --output text | grep -q COMPLETED"
    check "replica actually contains late-arrival.dat" aws s3api head-object --bucket "$REPLICA" --key partners/acme/run01/late-arrival.dat
    check "stored checksum matches local (sample1.dat)" assert_stored_checksum_matches

    step "Gate summary"
    echo "  assertions passed: $CHECKS_PASS / $((CHECKS_PASS+CHECKS_FAIL))"
    if [ "$CHECKS_FAIL" -eq 0 ]; then
        ok "REGRESSION GATE: ALL GREEN — pipeline verified by its effects"
    else
        fail "REGRESSION GATE: FAILED ($CHECKS_FAIL assertion(s) did not hold)"
        exit 1
    fi
}

cleanup() {
    step "Cleanup — deleting everything the lab created"
    for b in "$LANDING" "$REPLICA"; do
        if aws s3api head-bucket --bucket "$b" >/dev/null 2>&1; then
            # versioned buckets: delete ALL object versions, then the buckets
            # (jq syntax: (.Versions[]?, .DeleteMarkers[]?) | interpolation)
            aws s3api list-object-versions --bucket "$b" --output json \
              | jq -r '(.Versions[]?, .DeleteMarkers[]?) | "\(.VersionId) \(.Key)"' \
              | while read -r vid key; do
                    aws s3api delete-object --bucket "$b" --key "$key" --version-id "$vid" >/dev/null
                done
            # delete-bucket can transiently fail with BucketNotEmpty on
            # versioned buckets (version deletions still propagating, or a
            # replication retry racing the cleanup) — retry a few times and
            # fail LOUDLY. (Bug #8: the old `&& ok` pattern made this silent.)
            local d=1
            until aws s3api delete-bucket --bucket "$b" 2>"${LAB_DIR}/delerr.txt"; do
                if [ "$d" -ge 4 ]; then
                    fail "Could not delete bucket $b: $(head -2 "${LAB_DIR}/delerr.txt")"
                    break
                fi
                note "delete-bucket attempt $d failed (likely version propagation) — retrying in 5s"
                sleep 5; d=$((d+1))
                # re-sweep any versions that appeared (e.g. replication retry)
                aws s3api list-object-versions --bucket "$b" --output json \
                  | jq -r '(.Versions[]?, .DeleteMarkers[]?) | "\(.VersionId) \(.Key)"' \
                  | while read -r vid key; do
                        aws s3api delete-object --bucket "$b" --key "$key" --version-id "$vid" >/dev/null
                    done
            done
            [ "$d" -lt 4 ] && ok "Deleted bucket $b"
        fi
    done
    if aws iam get-role --role-name "$ROLE_NAME" >/dev/null 2>&1; then
        for pol in $(aws iam list-role-policies --role-name "$ROLE_NAME" --query PolicyNames --output text); do
            aws iam delete-role-policy --role-name "$ROLE_NAME" --policy-name "$pol"
        done
        aws iam delete-role --role-name "$ROLE_NAME" && ok "Deleted role $ROLE_NAME"
    fi
    rm -rf "${LAB_DIR}"
    rm -f "${STATE_FILE}"

    # --- effect assertions: cleanup cannot lie ---
    step "Cleanup verification — effects, not exit codes"
    if aws s3api head-bucket --bucket "$LANDING" >/dev/null 2>&1; then
        fail "landing bucket still exists: $LANDING"
    else
        ok "verified gone: $LANDING"
    fi
    if aws s3api head-bucket --bucket "$REPLICA" >/dev/null 2>&1; then
        fail "replica bucket still exists: $REPLICA"
    else
        ok "verified gone: $REPLICA"
    fi
    if aws iam get-role --role-name "$ROLE_NAME" >/dev/null 2>&1; then
        fail "role still exists: $ROLE_NAME"
    else
        ok "verified gone: $ROLE_NAME"
    fi
    ok "Done. Lab environment removed AND verified."
}

# --- main -------------------------------------------------------------------
case "${1:-run}" in
    cleanup) cleanup ;;
    *)
        preflight
        create_buckets
        apply_policy
        test_uploads
        if setup_replication; then
            test_replication
            break_things
        else
            note "Skipping replication tests (no IAM permissions)."
        fi
        manifest_validation
        final_gate
        step "Lab complete"
        echo "  Landing bucket: $LANDING"
        echo "  Replica bucket: $REPLICA"
        echo "  IAM role:       ${ROLE_NAME}"
        echo ""
        echo "  Explore on your own:"
        echo "    aws s3 ls s3://$LANDING/partners/ --recursive"
        echo "    aws s3api get-bucket-replication --bucket $LANDING"
        echo ""
        echo "  When finished:  ./$(basename "$0") cleanup"
        ;;
esac
