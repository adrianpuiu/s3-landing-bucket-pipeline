---
name: aws-s3-data-transfer
description: "Use when building, operating, or debugging S3 landing buckets for file-transfer / MFT pipelines — wiring S3 event notifications to SQS or Lambda, manifest/SHA-256 batch validation, GxP transfer records and object-level audit trails, S3 replication, or effect-verified provision/teardown. Debug triggers: S3 events not arriving in the queue or silent right after enabling notifications, replication stuck PENDING or FAILED or not starting, replication config rejected for missing Priority, uploads denied by bucket policy or failing with AccessControlListNotSupported, re-runs overwriting manifests or records, aws s3 sync skipping changed files, cleanup deleting nothing, delete-bucket failing BucketNotEmpty, checksum mismatches or missing stored checksums, multipart composite-checksum confusion, 503 SlowDown, no record of who deleted an object. Live-verified API errors: InvalidNamespaceHeader, ParamValidation on BlockedEncryptionTypes or SQS Attributes.Policy; needing checksums enforced by bucket policy."
---

# AWS S3 Data Transfer Operations

## Overview

Patterns for the S3 landing-bucket pipeline: external partners upload
batches, the bucket announces arrivals, the manifest's arrival event triggers
validation, and every batch ends in a machine-readable transfer record.
Findings 1–12 were run end to end against live AWS (full cycle green,
verified teardown, zero spend); findings 9–12 came from a same-day
verification drill. Items marked **doc-verified** were read in AWS
documentation and checked against the CLI's service model but not exercised
live — trust them accordingly. See
[references/verified-findings.md](references/verified-findings.md) for the
error messages, diagnosis paths, exact working JSON shapes, and sources.

**Core principle:** the pipeline never trusts exit codes or event order —
it asserts observable effects and triggers on the manifest, not on data-file
events.

## When to use

- Building or operating a landing bucket that receives partner transfers
- Wiring S3 → SQS/Lambda/EventBridge event notifications
- Designing batch validation (checksums, manifests, transfer records)
- Protecting manifests and transfer records from overwrite by a re-run, or
  needing an object-level audit trail (who uploaded / deleted)
- Hitting one of the verified API errors above (see Findings table)
- Operating in a GxP/regulated context that needs audit-shaped records

**When NOT to use:** general S3 questions (storage class, lifecycle policy
design — use the `aws-storage` skill), EventBridge custom-bus work
(`amazon-eventbridge-event-bus`), or compute-form-factor decisions
(`aws-serverless`).

## The pipeline pattern

```mermaid
flowchart LR
    P["Partner upload"] --> D["data files"]
    P --> M["MANIFEST.sha256<br/>(uploaded last — the marker)"]
    D --> S3[("S3 landing bucket")]
    M --> S3
    S3 -->|"s3:ObjectCreated:*<br/>prefix filter"| Q["SQS queue"]
    Q --> C["idempotent consumer<br/>(dedup on sequencer)"]
    C -->|"key ends with MANIFEST?"| V["head-object sweep:<br/>ChecksumSHA256 vs manifest"]
    V --> REC["transfer record JSON+MD"]
```

Design rules, each earned live:

1. **The manifest is the batch-complete marker.** Validation triggers on its
   arrival event, never on data-file events — S3 delivery is at-least-once
   and unordered (observed: the manifest event arrived *before* the last
   data file's). Validation reads object state via `head-object`, so late
   events are harmless. **But a fresh notification configuration emits no
   `ObjectCreated` events at all for ~5 minutes (Finding 9)** — give the
   consumer a LIST-based catch-up scan of the manifest prefix so a missed
   event is recovered, not fatal.
2. **One destination per notification config entry.** Fan-out = SNS
   subscriptions or EventBridge rules. EventBridge is a per-bucket switch
   (ALL events; filter in rules) — not configured per event type.
3. **The consumer is idempotent.** Dedup on bucket + key + `sequencer`;
   duplicates become no-ops.
4. **The `s3:TestEvent` proves wiring, not event flow.** Enabling a
   notification publishes one within 0–2 s, and its arrival confirms the
   queue policy. It proves **nothing** about whether `ObjectCreated` events
   will flow: a fresh configuration emits none for ~5 minutes (Finding 9).
   Treat a missing TestEvent after ~2 minutes as a wiring failure — but do
   not treat its presence as a green light for the pipeline.
5. **Permissions are the #1 silent failure.** The S3 service principal
   needs `sqs:SendMessage` / `sns:Publish` / `lambda:InvokeFunction` on the
   target, scoped with an `aws:SourceAccount` condition (confused-deputy
   protection). `put-bucket-notification-configuration` validates the
   permission at PUT time — a rejected PUT usually means queue policy.
6. **No FIFO through the direct path.** SNS FIFO / SQS FIFO are not valid
   direct destinations; ordered consumption is EventBridge rule → SQS FIFO.
   Function/queue/topic must be in the bucket's Region; events ≤ 64 KB.
7. **Records are write-once.** An upload can carry a precondition that S3
   itself evaluates: `If-None-Match: *` fails with `PreconditionFailed` if
   the key exists (CLI: `cp --no-overwrite`, `put-object --if-none-match
   "*"`). A re-run that trips it has hit the control, not a bug. Note
   `cp --no-overwrite` **exits 0 when it skips** a file (Finding 11) —
   detect the skip by effect (ETag unchanged), never by exit code.
8. **The audit trail is opt-in — and verify it delivers.** Object-level
   actions are CloudTrail **data events** — off by default, billed, and
   recoverable only if enabled *before* the event; for GxP, enabling them
   belongs in `provision`. But enabling is not enough: in a live test
   (2026-12-13) object-level `PutObject`/`DeleteObject` events did **not**
   arrive within 10 minutes while bucket-level events did — confirm
   object-level events actually reach the log bucket (addendum E).

Queue policy (working shape, verified live):

```json
{
  "Version": "2012-10-17",
  "Statement": [{
    "Sid": "AllowS3EventNotification",
    "Effect": "Allow",
    "Principal": { "Service": "s3.amazonaws.com" },
    "Action": "sqs:SendMessage",
    "Resource": "arn:aws:sqs:REGION:ACCOUNT:QUEUE",
    "Condition": { "StringEquals": { "aws:SourceAccount": "ACCOUNT" } }
  }]
}
```

**Apply it stringified** — see Finding 3 below. Notification config with
prefix filter, plus the EventBridge "Object Created" rule shape, are in
[references/verified-findings.md](references/verified-findings.md).

## The discipline (applies to any AWS automation)

- **Exit code 0 is a claim; the observed effect is the evidence.** End
  every phase with assertions on state (`get-bucket-versioning` says
  `Enabled`, the policy carries the SID, the record exists and says PASS),
  and exit non-zero on any failure. Makes the script a CI-usable gate.
- **Verify teardown the same way** — `head-bucket` 404, queue
  `NonExistentQueue`. Deletion verified, not assumed.
- **When the CLI rejects a parameter shape, don't guess:**
  `aws <command> --generate-cli-skeleton` prints the service model's own
  truth. This diagnosed two of the findings below in seconds.
- **Prove impossibility with a control experiment.** Claim "no X exists"?
  Sweep the candidates with one known-good control — if the control passes
  and the candidates fail, the allowlist probe is trustworthy (Finding 4).

## Debugging triage — symptom → first checks, in order

| Symptom | Check in this order |
|---|---|
| S3 events not arriving | config enabled/changed < ~5 min ago? A fresh configuration emits no `ObjectCreated` events for ~5 min (Finding 9) → `s3:TestEvent` arrived on enable? → queue policy grants `sqs:SendMessage` to `s3.amazonaws.com` with `aws:SourceAccount` → prefix filter actually matches the key (**case-sensitive**) → queue and bucket in the same Region |
| Replication PENDING → FAILED | role policy: object-level actions on `bucket/*` — **the #1 cause**, fails silently by default → subscribe to `s3:Replication:OperationFailedReplication` for the cause *(doc-verified)* → rule carries `Priority` (V2 schema) → versioning on BOTH buckets → read `ReplicationStatus` via head-object. **After fixing: only NEW uploads replicate** — the failed object stays FAILED (re-upload it, or backfill via S3 Batch Operations) |
| Replication not even starting | rule's prefix/tag filter matches the object → replication role exists and trusts `s3.amazonaws.com` |
| Upload denied by policy | which Sid fired — Null-deny prefix match? `aws:SecureTransport`? (checksums cannot be policy-enforced — Finding 4) |
| Upload fails `AccessControlListNotSupported` (400) | S3 accepts an ACL only when it equals owner-full-control — `private`, `bucket-owner-full-control`, a grant to the owner are fine; `public-read`, grants to others, and any `put-bucket-acl` are rejected (Finding 10) → strip public/other ACLs and bucket-ACL writes from the uploader; ownership is automatic now |
| Checksum missing or mismatched | `--checksum-mode ENABLED` on head-object? → multipart upload stores a **composite** of part checksums (download + re-hash, or Batch Ops) → single-part put-object carries the full-object hash |
| Batch moved with `aws s3 sync`, content wrong | `sync` copies by size + timestamp only — it is never an integrity control → validate via the manifest sweep |
| Validation can't find an object | event keys arrive **URL-encoded** (`batch%201`) — decode before matching |
| Re-run replaced a manifest or record | write them with a precondition (`--no-overwrite`, `--if-none-match "*"`) → a `412` on re-run is the control working |
| `503 SlowDown` mid-transfer | retry with backoff → ramp the request rate → spread keys across prefixes (limits are per prefix) |
| Presigned upload URL dies early | generated from role / temporary credentials → it ends with the session, however long you asked for |
| "Who uploaded / deleted this object?" | CloudTrail data events enabled on the bucket **before** the event? If not, it is not recoverable → enable at `provision` — and verify object-level events actually arrive (a live test saw none within 10 min while bucket-level events did; addendum E) |
| Cleanup "succeeded" but resources remain | count the resources; verify by effect — head-bucket 404, `NonExistentQueue`. **A just-deleted bucket can transiently still resolve for seconds — retry the check before declaring failure**. `delete-object` without `--version-id` on a versioned bucket *adds* a delete marker — enumerate `list-object-versions`; `delete-bucket` also fails on an attached access point or an explicit Deny; lifecycle rules for noncurrent versions, expired markers and incomplete uploads bound the cost — they run once a day, so they are cost control, not deletion |

## Verified findings (live, 2026-12)

| # | Finding | Fix |
|---|---|---|
| 1 | `--bucket-namespace account-regional` **requires** bucket name suffix `-[accountId]-[region]-an` (`InvalidNamespaceHeader` otherwise) | derive the name in preflight — deterministic suffix keeps provisioning idempotent |
| 2 | `BlockedEncryptionTypes` takes an **object** `{"EncryptionType": ["SSE-C"]}` (enum `NONE\|SSE-C`), not a flat list | diagnose via `--generate-cli-skeleton` |
| 3 | SQS `Attributes.Policy` must be a **stringified JSON string**, not a nested object | `jq -n --rawfile policy p.json '{Policy: $policy}'` |
| 4 | **No checksum condition keys exist** in S3 bucket policies — checksum enforcement cannot be policy-based | the validation layer is the enforcement point; policy can only carry unrelated Null-denies (e.g. `s3:x-amz-storage-class`) |
| 5 | **Unordered delivery is real** (manifest event before last data file, seen within 6 events) | manifest-marker design — never depend on event order |
| 6 | Replication rules **require `Priority`** (V2 replication schema) — the config is rejected without it | the error names its own fix; add it |
| 7 | Replication role: object-level actions scoped to the **bucket ARN** → replication fails **silently** (PENDING → FAILED, no error) | scope `s3:GetObjectVersionForReplication`/`ReplicateObject` etc. to `bucket/*` |
| 8 | A cleanup script can report success while deleting nothing | effect-verify teardown: count resources after; assert head-bucket 404 / queue gone |
| 9 | A **fresh notification configuration emits no `ObjectCreated` events for ~5 minutes**; the `TestEvent` arrives in 0–2 s and proves nothing about real events | wait ~5 min after (re-)enabling, or add a LIST-based catch-up scan of the manifest prefix |
| 10 | S3 accepts an ACL **only when it equals owner-full-control** — `private`, `bucket-owner-full-control`, grants to the owner pass; `public-read`, grants to others, `put-bucket-acl` fail with `AccessControlListNotSupported` | strip public/other ACLs and bucket-ACL writes; ownership is automatic |
| 11 | Conditional writes work as documented (`PreconditionFailed` on violation; `If-Match` takes the **unquoted** ETag); `cp --no-overwrite` **exits 0 when it skips** a file | write records with a precondition; detect skips by effect (ETag), not exit code |
| 12 | `delete-object` without `--version-id` **adds** a delete marker; `delete-bucket` fails with `BucketNotEmpty` / `BucketHasAccessPointsAttached`; access points are `s3control`, not `s3api` | enumerate `list-object-versions`, delete Key+VersionId; use `s3control` for access points |

Full error messages and diagnosis paths:
[references/verified-findings.md](references/verified-findings.md).

**Doc-verified addenda A–G** (read in AWS docs, checked against the CLI
service model) cover conditional writes, `aws s3 sync`, event delivery
timing, replication failure events, ACLs, deleting a versioned bucket, the
opt-in audit trail, `503 SlowDown`, and presigned-URL expiry. Addenda A, C
and D have since been **verified or corrected live (Findings 10–12)**;
addendum B is superseded by Finding 9. The rest remain doc-verified — the
reference file marks each.

## Working implementations to adapt

All three scripts are in this repository's root:

- **`landing-stack.sh`** — the 7-subcommand manager (provision / notify /
  simulate / consume / verify / teardown), all findings already baked in
- **`s3-lab.sh`** — the primitives lab (Null-deny policy, replication,
  checksum comparison, deliberate breakage)
- **`aws-cost-check.sh`** — cost dead-man's switch (missing data is an
  error, never a silent pass)

Install this skill globally (pi, Claude Code, and Codex all discover
`~/.agents/skills/`):

```bash
cp -r .agents/skills/aws-s3-data-transfer ~/.agents/skills/
```

## Common mistakes

- Validating per data-file event instead of per manifest → races, partial
  batches, double work
- Trusting notification-config acceptance as "wired" → the TestEvent proves
  the queue policy, but a fresh config emits no real events for ~5 min
  (Finding 9) — give the consumer a catch-up path
- Embedding JSON objects into SQS attribute maps → stringify (Finding 3)
- Writing unversioned buckets → versioning is required for replication and
  cheap insurance for a landing zone
- Cleanup scripts that report success while deleting nothing → count
  resources after teardown
- Declaring the TestEvent missing before ~2 minutes → false wiring failures
- Using `aws s3 sync` as the integrity check → it ignores content
- Trusting "no error" from replication without subscribing to
  `OperationFailedReplication` events → the cause is being dropped
- Calling `delete-object` without a version id during teardown → it adds a
  delete marker instead of removing one
- Assuming object-level access is audited by default → data events are opt-in
- Triggering validation right after enabling notifications → the config needs
  ~5 minutes before real events flow (Finding 9); add a LIST catch-up scan
- Trusting `cp --no-overwrite`'s exit code → it exits 0 when it skips a file;
  check the effect (Finding 11)
