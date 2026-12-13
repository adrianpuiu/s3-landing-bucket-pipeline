# Verified findings — full detail

Findings 1–8 were observed against live AWS (account region eu-north-1,
AWS CLI 2.35.21) on 2026-12-13, during two full pipeline runs; findings
9–12 came from a same-day verification drill (`doc-verified-drill.sh`,
three runs, 47 checks). All error messages are verbatim from the API.
The last section, *Doc-verified addenda*, records facts read in AWS
documentation the same day and checked against the CLI's own service model;
where a drill has since verified or corrected one, the addendum says so.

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

**Context (doc-verified, 2026-12-13):** since 2026-04-06 Amazon S3 disables
SSE-C by default for all new general purpose buckets — and for new writes in
existing buckets of accounts with no SSE-C usage. The explicit setting still
earns its place: it documents intent, and it covers the accounts AWS left
untouched.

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

**Why it bites:** nothing surfaces by default — no error on the upload, no
event delivered, no log line, no alert. Only the absence of the effect.
`PENDING → FAILED` is the signature of a role that cannot act.

**Getting the cause (doc-verified, 2026-12-13):** the silence is a
subscription gap, not an absence of signal. Activate the
`s3:Replication:OperationFailedReplication` event notification on the source
bucket — AWS's Knowledge Center recommends exactly this "to determine the
cause of the failure". Its checklist, in order: minimum S3 permissions →
additional S3 permissions → KMS permissions → cross-account KMS permissions →
explicit deny / conditional allow statements → bucket keys → object ACLs →
source object ownership → the rule's filter. Test with one fresh object after
each change. Objects already FAILED — and every object that predates the
rule — replicate only through S3 Batch Replication.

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

## Finding 9 — a fresh notification configuration emits no ObjectCreated events for ~5 minutes

**Observed (three drill runs, eu-north-1, 2026-12-13):**

| Upload, relative to `put-bucket-notification-configuration` | Result |
|---|---|
| `s3:TestEvent` | enqueued 0–2 s after the config — the config operation itself publishes it |
| +8 s / +77 s / +146 s (three groups of 5 objects) | **no event**, still none at +470 s |
| +240 s probe | **no event** by +470 s |
| +300 s / +360 s / +420 s probes | **event in 0–1 s**, one copy each |

A separate run: 16 uploads inside the config's first ~2.5 minutes never
arrived; one upload at ~+6:45 arrived in 8 s — **three times** (at-least-once,
observed live).

**Consequences.**

- A `TestEvent` proves the wiring and the queue policy. It proves **nothing**
  about whether object events will flow.
- `notify` immediately followed by `simulate` can lose the very manifest
  event that triggers validation. After (re-)enabling a notification config,
  wait ~5 minutes before relying on real events — or give the consumer a
  LIST-based catch-up scan of the manifest prefix so a missed event is
  recovered instead of fatal.
- The early events are not delayed: none appeared within ~5–7 minutes of
  their uploads. They are simply not delivered.

---

## Finding 10 — ACLs: only owner-equivalent ACLs are accepted

**Rule (16/16 probes, identical on an account-regional-namespace bucket and
on a classic bucket):** an ACL-bearing request is accepted **only when it is
equivalent to the bucket OWNER holding FULL_CONTROL**; everything else fails
with:

```
An error occurred (AccessControlListNotSupported) when calling the PutObject
operation: The bucket does not allow ACLs
```

| Request | Result |
|---|---|
| `put-object --acl bucket-owner-full-control` | accepted |
| `put-object --acl private` | accepted |
| `put-object --grant-full-control id=<owner>` | accepted |
| `create-bucket --acl private` | accepted |
| `put-object --acl public-read` | **rejected** |
| `put-object --grant-read` — even to the owner, even to AllUsers | **rejected** |
| `put-bucket-acl --acl private` (the *bucket's* ACL) | **rejected** |

**Why this matters.** The April 2023 breakage hit tools that write the
*bucket's* ACL or a *public* ACL — CloudFormation `AccessControl`, Terraform
`aws_s3_bucket_acl`, uploaders passing `public-read`. Ordinary uploads that
omit the ACL, or pass `private` or `bucket-owner-full-control`, are fine.
This corrects the doc-reading in addendum C, which said
`bucket-owner-full-control` uploads are rejected — the live API accepts it.

---

## Finding 11 — conditional writes and deletes: exact live behavior

- `If-None-Match: *` on an absent key → accepted. On an existing key →
  `An error occurred (PreconditionFailed) when calling the PutObject
  operation: At least one of the pre-conditions you specified did not hold`
  (HTTP 412). The same PUT **without** the precondition overwrites and
  returns a new `VersionId`.
- `If-Match` takes the **unquoted** ETag: `head-object` returns it wrapped in
  double quotes (`"52366a…"`); strip them before passing it.
- Conditional delete with a wrong ETag → the same `PreconditionFailed`, from
  `DeleteObject`.
- `If-None-Match` write **succeeds when the current version is a delete
  marker** — "no current object version … or the current object version is a
  delete marker" holds live.
- `aws s3 cp --no-overwrite` uploads when the key is absent; when the key
  exists it **leaves the object untouched and exits 0** —
  `Completed 16 Bytes/16 Bytes (51 Bytes/s) with 1 file(s) remaining`.
  A skipped file is not an error for the CLI: detect the skip by effect
  (ETag unchanged), never by exit code.

---

## Finding 12 — deleting a versioned bucket: markers accumulate, and the errors name themselves

- `delete-object` without `--version-id` **adds a delete marker**; a second
  call adds **another** (1 version + 1 marker → 1 version + 2 markers).
- A plain `head-object` on such a key returns
  `An error occurred (404) when calling the HeadObject operation: Not Found`
  while the original version still exists.
- `delete-bucket` with versions present →
  `An error occurred (BucketNotEmpty) when calling the DeleteBucket
  operation: The bucket you tried to delete is not empty. You must delete
  all versions in the bucket.`
- `delete-bucket` with an access point attached →
  `An error occurred (BucketHasAccessPointsAttached) when calling the
  DeleteBucket operation: Bucket has access points attached and cannot be
  deleted.` Access points belong to the S3 **control** API
  (`aws s3control create-access-point --account-id … --bucket … --name …`),
  not `s3api`.
- Teardown must enumerate `list-object-versions` and delete Key + VersionId
  pairs. Watch the jq precedence trap that caused a real leftover in drill
  run 1 — `,` binds tighter than `|`, so this silently drops every delete
  marker:

  ```jq
  [.Versions[]? | {Key,VersionId}, .DeleteMarkers[]? | {Key,VersionId}]   # WRONG
  [(.Versions[]? | {Key,VersionId}), (.DeleteMarkers[]? | {Key,VersionId})]  # right
  ```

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

**Two doc-verified neighbors of that caveat (2026-12-13):**

- *Default checksums are transport integrity, not independent evidence.* The
  AWS CLI S3 FAQ: "By default, the Cyclic Redundancy Check 64 (CRC64NVME)
  algorithm is used to calculate checksums … If it does not match the
  checksum provided, the object will not be stored." Since 2024-12-01 the
  latest SDKs compute CRC-based checksums automatically, and S3 "stores a
  CRC-based whole-object checksum in object metadata, even for multipart
  uploads". The uploader's own tool vouching for its own upload is useful —
  a manifest hash computed by the *sender* and compared on *your* side is
  the independent check.
- *`aws s3 sync` is never an integrity control.* It decides what to copy from
  size and timestamp only. AWS maintainer, aws-cli #9693 (2025-09-02):
  "Checksum-based comparison for sync is being tracked in … issues/599, and
  the team is definitely aware that this is one of the most requested
  features for the S3 customization." Same size + different content =
  silently skipped.

---

## Doc-verified addenda (2026-12-13)

Read in AWS documentation on the same day and checked against the CLI's
service model (`--generate-cli-skeleton`, CLI 2.35.21) — **not** exercised
against live AWS. Promote each to a numbered finding only after a live drill.

### A — Write-once records: conditional writes and deletes

**Promoted to live — see Finding 11** for the exact behavior, the verbatim
`PreconditionFailed` error, and the `cp --no-overwrite` exit-0 skip. The
original doc-verified text follows.

**Fact.** A write can carry a precondition that S3 itself evaluates.
`If-None-Match: *` fails if the key already exists; `If-Match: <ETag>` fails
unless the object is unchanged. Failure is `412 Precondition Failed`
(`409 Conflict` under a concurrent delete). On a versioned bucket an
`If-None-Match` write succeeds when there is no current version of that name
or the current version is a delete marker. Requests must use Signature
Version 4, and bucket owners can enforce conditional writes by bucket policy.

**CLI shapes (parameters confirmed in the CLI service model):**

```bash
# high-level convenience (CLI >= 2.33.0): the CLI transfers only files not
# already present at the destination
aws s3 cp transfer-record.json "s3://$BUCKET/records/$BATCH.json" --no-overwrite

# API-level: the precondition is evaluated by S3, not by the client
aws s3api put-object --bucket "$BUCKET" --key "partner-x/$BATCH/MANIFEST.sha256" \
    --body MANIFEST.sha256 --if-none-match "*"

# delete only if the object is still the version you looked at
aws s3api delete-object --bucket "$BUCKET" --key "$KEY" --if-match "$ETAG"
```

Conditional deletes need `s3:DeleteObject` **and** `s3:GetObject`, evaluate
"only … the current version of the object", and can be required by bucket or
IAM policy.

**Why a re-run hitting `412` is a success.** The consumer and validation
steps are idempotent; the *artifacts* should be immutable. Write manifests and
transfer records with a precondition so a second run fails loudly at the
write instead of replacing history.

*Sources: S3 User Guide, "How to prevent object overwrites with conditional
writes" and "How to perform conditional deletes"; aws-cli #2874 (opened
2017-10-06, 251 reactions, closed completed 2026-01-20 — CLI 2.33.0 added
`--no-overwrite`); What's New 2025-09-16 (conditional deletes).*

### B — Event delivery has a time bound you must allow for

**Superseded by measurement — see Finding 9.** The Knowledge Center's "can
sometimes take 1 minute or longer" understates it for a *fresh*
configuration: `ObjectCreated` events are not delivered at all for roughly
the first 5 minutes, while the `TestEvent` arrives in 0–2 s. The original
doc-verified text follows.

**Fact.** "Amazon S3 usually delivers event notifications in seconds but can
sometimes take 1 minute or longer." A wiring check that gives up sooner
reports a false failure.

**Rule.** Treat a missing `s3:TestEvent` as a wiring failure only after at
least 2 minutes; before that it is "not yet".

**Two neighbors, verbatim from the User Guide.** "Only one destination can
be specified for each event notification." And for filters: "If your prefix
or suffix contains a space, you must replace it with the '+' character. If
you use any other special characters … you must enter them in URL-encoded
(percent-encoded) format."

*Sources: re:Post Knowledge Center, "How do I troubleshoot Amazon S3 event
notifications that didn't invoke my Lambda function?"; S3 User Guide, "Event
notification types and destinations" and "Configuring event notifications
using object key name filtering".*

### C — `AccessControlListNotSupported` on upload

**Corrected by live probing — see Finding 10.** The rule is narrower than
the doc wording suggests: ACLs equivalent to owner-full-control (including
`private` and grants to the owner) are **accepted**; public ACLs, grants to
others, and any write of the bucket's own ACL are **rejected**. The original
(doc-verified) text below overstated the rejection.

**Error:** HTTP 400, `AccessControlListNotSupported`.

**Cause.** Since April 2023 every new bucket has ACLs disabled
(`BucketOwnerEnforced`): "PUT requests that contain other ACLs … fail and
return a 400 error with the error code `AccessControlListNotSupported`." Any
uploader still sending `--acl bucket-owner-full-control`, `x-amz-acl`, or an
IaC ACL resource is rejected. For scale: GitHub issues mentioning the string
went from 25 in the twelve months before the change to 96 in the nine months
after.

**Fix.** Remove the ACL arguments from the partner's or pipeline's uploader.
Ownership of everything written into the bucket is the bucket owner's
automatically — which is what the old `bucket-owner-full-control` ACL was
for.

*Sources: S3 User Guide, "Object Ownership"; AWS News Blog, "Heads-Up:
Amazon S3 Security Changes Are Coming in April of 2023"; GitHub Search API,
2026-12-13.*

### D — Emptying and deleting a versioned bucket

**Promoted to live — see Finding 12** for the verbatim `BucketNotEmpty` and
`BucketHasAccessPointsAttached` errors, the marker-accumulation counts, and
the jq precedence trap. The original doc-verified text follows.

**Facts.**

- "If you use a `DeleteObject` request where the current version is a delete
  marker (without specifying the version ID of the delete marker), Amazon S3
  does not delete the delete marker, but instead PUTs another delete marker."
  A teardown loop that calls `delete-object` without `--version-id` adds
  markers instead of removing them. Enumerate `list-object-versions` and
  delete each Key + VersionId, markers included.
- `delete-bucket` also fails when an access point is attached to the bucket,
  when the caller lacks `s3:DeleteBucket`, or when an explicit Deny matches.
- "Amazon S3 lifecycle rules run once each day." Lifecycle
  (`NoncurrentVersionExpiration`, `ExpiredObjectDeleteMarker`,
  `AbortIncompleteMultipartUpload`) bounds cost and keeps history from
  piling up — it is not a way to empty a bucket now.
- Names are global and permanent: "As a best practice, don't delete the
  bucket. Instead, empty it." Delete for a lab or a decommission; empty for
  a production landing zone whose name a partner already knows.

*Sources: S3 User Guide, "Managing delete markers"; re:Post Knowledge
Center, "Why can't I delete my Amazon S3 bucket?" and "How do I use a
lifecycle configuration rule to empty an S3 bucket?".*

### E — The audit trail is opt-in

**Fact.** "By default, CloudTrail records bucket-level events."
Object-level actions — `PutObject`, `GetObject`, `DeleteObject` — are
CloudTrail **data events**: they must be switched on for the bucket, they are
billed, and "you must turn on logging for the bucket before the deletion
event occurs." Server access logs are the fallback and arrive "on a
best-effort basis … might be incomplete."

**Consequence for GxP.** A transfer record is application-level evidence.
"Who uploaded or deleted this object, from where?" is answerable only if data
events were enabled at bucket creation. Make that part of `provision`, and
budget for it.

**Live test (2026-12-13, eu-north-1) — verify, do not assume.** A trail with
an object-level selector (`resources.type = AWS::S3::Object`,
`resources.ARN` StartsWith the bucket) was created, and `PutObject` +
`DeleteObject` were run against both a namespace bucket and a classic bucket.
Within 10 minutes: log files were created and delivered (in the
`{"Records":[…]}` wrapper format — parse `.Records[]`, not the top level), and
management plus **bucket-level** S3 events (`GetBucketNotification`,
`GetBucketLogging`, `GetBucketEncryption`, `AssumeRole`) arrived — but
**no `AWS::S3::Object` event arrived at all**, for either bucket type. So
enabling data events is necessary but not sufficient: **confirm that
object-level events actually reach the log bucket.** If your account behaves
this way, the "who deleted this object" trail is not available via data
events — escalate to AWS support or use another mechanism. (A window longer
than 10 minutes was not tested; bucket-level events arrived within ~8.)

*Source: re:Post Knowledge Center, "How can I audit deleted or missing
objects from my Amazon S3 bucket?".*

### F — `503 SlowDown` under bulk load

**Fact.** "Amazon S3 supports at least 3,500 PUT/COPY/POST/DELETE or 11,000
GET/HEAD requests per second per partitioned prefix … Scaling of partitioned
prefixes happens gradually and is not instantaneous. While Amazon S3 is
scaling … you might see some 503 (Slow Down) errors."

**Fix, in order.** Retry with backoff → ramp the request rate gradually →
spread keys across prefixes → monitor 5xx counts. (The Knowledge Center
article on this still quotes 5,500 reads per second; the User Guide says
11,000, after AWS's 2026-11 read-rate increase.)

*Sources: S3 User Guide, "Optimizing Amazon S3 performance"; re:Post
Knowledge Center, "How do I troubleshoot an HTTP 500 or 503 error from
Amazon S3?".*

### G — Presigned upload URLs that die early

**Fact.** With IAM-user keys a presigned URL is "valid up to 7 days"; with
temporary credentials it "expires when the role session expires, even if you
specify a longer expiration time"; made in the console, at most 12 hours.

**Diagnosis.** A partner's upload URL generated from a role session stops
working at session end — a credential-lifetime problem, not a policy one.
Generate the URL with credentials whose lifetime covers the transfer, or
refresh it inside the session lifetime. The trade-off is real: IAM-user keys
outlive sessions but are long-lived secrets.

*Sources: S3 User Guide, "Downloading and uploading objects with presigned
URLs" and "Sharing objects with presigned URLs".*
