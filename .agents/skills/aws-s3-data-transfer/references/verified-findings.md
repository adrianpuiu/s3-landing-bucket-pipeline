# Verified findings — full detail

Every finding below was observed against live AWS (account region eu-north-1,
AWS CLI 2.35.21) on 2026-12-13, during two full pipeline runs. Error messages
are verbatim from the API.

---

## Finding 1 — account-regional bucket namespace demands a name suffix

**Error (verbatim):**

```
An error occurred (InvalidNamespaceHeader) when calling the CreateBucket
operation: The requested bucket name did not include the account-regional
namespace suffix, but the provided x-amz-bucket-namespace header value is
account-regional. Specify -[accountId]-[region]-an as the bucket name suffix
to create a bucket in your account-regional namespace, or remove the header.
```

**Fix:** derive the name deterministically (keeps provisioning idempotent —
same account + region always yields the same name):

```bash
ACCOUNT=$(aws sts get-caller-identity --query Account --output text)
REGION=$(aws configure get region)
BUCKET="landing-${ACCOUNT}-${REGION}-an"
aws s3api create-bucket --bucket "$BUCKET" \
    --bucket-namespace account-regional \
    --create-bucket-configuration "LocationConstraint=${REGION}"
```

(For us-east-1, omit `LocationConstraint`.) Note: guidance material that shows
`--bucket-namespace account-regional` with a bare bucket name is wrong — the
live API requires the suffix. Trust the first call's error, then the derived
pattern.

---

## Finding 2 — `BlockedEncryptionTypes` is an object, not a flat list

**Error (verbatim):**

```
An error occurred (ParamValidation) when calling the PutBucketEncryption
operation: Parameter validation failed:
Invalid type for parameter ServerSideEncryptionConfiguration.Rules[0].BlockedEncryptionTypes,
value: ['SSE-C'], type: <class 'list'>, valid types: <class 'dict'>
```

**Diagnosis (zero guessing):**

```bash
aws s3api put-bucket-encryption --generate-cli-skeleton
# → "BlockedEncryptionTypes": { "EncryptionType": ["NONE"] }
aws s3api put-bucket-encryption help | grep -A3 BlockedEncryptionTypes
# → "EncryptionType": ["NONE"|"SSE-C", ...]
```

**Working shape (verified accepted):**

```bash
aws s3api put-bucket-encryption --bucket "$BUCKET" \
    --server-side-encryption-configuration '{
      "Rules": [{
        "ApplyServerSideEncryptionByDefault": { "SSEAlgorithm": "AES256" },
        "BucketKeyEnabled": true,
        "BlockedEncryptionTypes": { "EncryptionType": ["SSE-C"] }
      }]
    }'
```

**Method rule:** when the CLI rejects a parameter shape,
`--generate-cli-skeleton` is the service model documenting itself. Use it
before searching docs.

---

## Finding 3 — SQS `Attributes.Policy` must be a stringified JSON string

**Error (verbatim):**

```
An error occurred (ParamValidation) when calling the SetQueueAttributes
operation: Parameter validation failed:
Invalid type for parameter Attributes.Policy, value: OrderedDict({...}),
type: <class 'collections.OrderedDict'>, valid types: <class 'str'>
```

SQS attribute maps take **string** values; the policy JSON must be embedded
as an encoded string, not a nested object:

```bash
jq -n --rawfile policy /tmp/queue-policy.json '{Policy: $policy}' \
    > /tmp/attrs.json
aws sqs set-queue-attributes --queue-url "$QUEUE_URL" \
    --attributes file:///tmp/attrs.json
```

The same trap bites any string-typed attribute map (`Notification` for SNS
subscriptions, tag maps, etc.).

---

## Finding 4 — S3 bucket policies have NO checksum condition keys

**Motivating claim to test:** "deny uploads that don't carry a checksum"
via bucket policy. **The feature does not exist.**

**The empirical sweep** (each key in a minimal deny policy, one
known-good control):

| Key | Verdict |
|---|---|
| `s3:x-amz-checksum-sha256` | INVALID |
| `s3:x-amz-checksum-algorithm` | INVALID |
| `s3:x-amz-sdk-checksum-algorithm` | INVALID |
| `s3:x-amz-checksum-type` | INVALID |
| `s3:x-amz-trailer` | INVALID |
| `s3:x-amz-storage-class` *(control)* | **VALID** |

The control validating proves the method: S3's policy validator rejects
unknown keys, so the probe is a reliable allowlist test.

**Design consequence:** the enforcement point for upload integrity is the
**validation layer** (manifest + checksum sweep on arrival), not the bucket
policy. Policies can still carry unrelated Null-deny patterns — e.g. require
a storage-class header on a specific prefix:

```json
{
  "Sid": "RequireStorageClassHeader",
  "Effect": "Deny",
  "Principal": "*",
  "Action": "s3:PutObject",
  "Resource": "arn:aws:s3:::BUCKET/policy-test/*",
  "Condition": { "Null": { "s3:x-amz-storage-class": "true" } }
}
```

---

## Finding 5 — unordered event delivery, observed

Within a single 6-object batch, the `MANIFEST.sha256` arrival event reached
the SQS queue **before** `data4.dat`'s. The S3 User Guide's contract
("at least once… aren't guaranteed to arrive in the same order") is not
theoretical. Design obligations:

- trigger on the manifest, read object state, never depend on event order
- dedup on `sequencer` (per-key ordering is recoverable from it; cross-key
  never)
- the `s3:TestEvent` published on notification-enable is a free wiring
  check — expect it, and treat its absence as a failure on first enable

---

## Finding 6 — replication rules require `Priority` (V2 schema)

**Symptom:** `put-bucket-replication` rejects the configuration — the error
names the missing field directly. The V2 replication configuration schema
requires a `Priority` integer on every rule (disambiguates overlapping
rules).

**Fix:** add `"Priority": 1` to the rule. When the error states its own
remedy, read it literally — it is the fastest diagnosis there is.

---

## Finding 7 — replication role scoped to the bucket ARN fails silently

**Symptom:** uploads report success; `ReplicationStatus` goes PENDING →
FAILED with **no error anywhere**. The replica bucket stays empty.

**Root cause (the #1 replication misconfiguration):** the role policy
grants object-level actions (`s3:GetObjectVersionForReplication`,
`s3:ReplicateObject`, `s3:ReplicateDeleteMarker`, `s3:ObjectOwnerOverride`)
against `arn:aws:s3:::bucket` — the **bucket ARN** — instead of
`arn:aws:s3:::bucket/*`. Object-level actions need object-level resources.

**Why it bites:** there is no error event, no log line, no alert — only the
absence of the effect. `PENDING → FAILED` is the signature of a role that
cannot act.

**Fix:** scope object-level actions to `bucket/*` (keep bucket-level
actions like `s3:GetReplicationConfiguration` on the bucket ARN).

**After the fix — verified by live drill:** only objects uploaded *after*
the fix replicate. The already-failed object keeps `ReplicationStatus:
FAILED` — that is expected, not a failed fix. Confirm the fix with a fresh
upload, and backfill the old object by re-uploading it or using S3 Batch
Operations.

*(Drill record, 2026-12: symptom reproduced exactly — upload exit 0,
PENDING → FAILED at t+30s, replica 404, rule Enabled, zero errors. Triage
found the root cause at step 1. Fix → new upload COMPLETED at t+30s,
replica verified by ContentLength. Old object stayed FAILED as predicted.)*

---

## Finding 8 — cleanup that reports success while deleting nothing

**Symptom:** a cleanup script exits 0; the buckets/queues still exist.

**Root cause:** the script trusted API call exit codes and pipeline success,
not observable state — and at least one call silently did nothing (wrong
name, already-purged state, swallowed error).

**Fix — effect-verified teardown:** after deleting, assert the effect:

```bash
aws s3api head-bucket --bucket "$BUCKET" 2>&1 | grep -q "404" \
  || { echo "FAIL: bucket still exists"; exit 1; }
aws sqs get-queue-url --queue-name "$Q" 2>&1 \
  | grep -q NonExistentQueue || { echo "FAIL: queue still exists"; exit 1; }
```

Also delete **all object versions and delete markers** (a versioned bucket
deletes only with Key + VersionId), and abort stale multipart uploads —
then delete the bucket itself.

**Retry note (observed live):** a bucket can still resolve via head-bucket
for seconds *after* a successful delete — eventual consistency. Retry the
verification (it cleared at t+10s in the drill) before declaring teardown
failed.

---

## Working wiring shapes

**Notification config (direct → SQS, prefix filter):**

```json
{
  "QueueConfigurations": [{
    "QueueArn": "arn:aws:sqs:REGION:ACCOUNT:QUEUE",
    "Events": ["s3:ObjectCreated:*"],
    "Filter": { "Key": { "FilterRules": [
      { "Name": "prefix", "Value": "partner-x/" }
    ]}}
  }]
}
```

**EventBridge "Object Created" rule (canonical shape from the EventBridge
User Guide; the object.key filter form is pattern-grade — verify before
deploying):**

```json
{
  "source": ["aws.s3"],
  "detail-type": ["Object Created"],
  "detail": {
    "bucket": { "name": ["BUCKET"] },
    "object": { "key": [{ "prefix": "partner-x/" }] }
  }
}
```

**Validation sweep (the checksum comparison):**

```bash
# single-part put-object uploads: S3's stored checksum IS the full-object hash
STORED=$(aws s3api head-object --bucket "$BUCKET" --key "$KEY" \
    --checksum-mode ENABLED --query ChecksumSHA256 --output text)
B64=$(printf '%s' "$SHA256_HEX" | xxd -r -p | base64)   # hex → base64
[ "$B64" = "$STORED" ]  # match = integrity proven
```

Caveats (both verified): `--checksum-mode ENABLED` is required (CLI 2.35+
hides checksums otherwise; the CLI also attaches a default CRC64NVME
FULL_OBJECT checksum to every upload), and **multipart uploads store a
composite of part checksums** — compare by downloading and re-hashing, or
use S3 Batch Operations' Compute-checksum job at rest. The object key in
event JSON arrives URL-encoded (`batch%201`) — decode before use.
