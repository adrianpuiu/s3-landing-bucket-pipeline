---
name: aws-s3-data-transfer
description: "Use when building, operating, or debugging S3 landing buckets for file-transfer / MFT pipelines — wiring S3 event notifications to SQS or Lambda, manifest/SHA-256 batch validation, GxP transfer records, S3 replication, or effect-verified provision/teardown cycles. Debug triggers: S3 events not arriving in the queue, replication stuck PENDING or FAILED or not starting, replication config rejected for missing Priority, uploads denied by bucket policy, cleanup reporting success but deleting nothing, checksum mismatches or missing stored checksums, multipart composite-checksum confusion. Live-verified API errors: InvalidNamespaceHeader, ParamValidation on BlockedEncryptionTypes or SQS Attributes.Policy, and the fact that bucket policies have no checksum condition keys."
---

# AWS S3 Data Transfer Operations

## Overview

Live-verified patterns for the S3 landing-bucket pipeline: external partners
upload batches, the bucket announces arrivals, the manifest's arrival event
triggers validation, and every batch ends in a machine-readable transfer
record. Everything here was run end to end against live AWS (full cycle
green, verified teardown, zero spend) — see
[references/verified-findings.md](references/verified-findings.md) for the
error messages, diagnosis paths, and exact working JSON shapes.

**Core principle:** the pipeline never trusts exit codes or event order —
it asserts observable effects and triggers on the manifest, not on data-file
events.

## When to use

- Building or operating a landing bucket that receives partner transfers
- Wiring S3 → SQS/Lambda/EventBridge event notifications
- Designing batch validation (checksums, manifests, transfer records)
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
   events are harmless.
2. **One destination per notification config entry.** Fan-out = SNS
   subscriptions or EventBridge rules. EventBridge is a per-bucket switch
   (ALL events; filter in rules) — not configured per event type.
3. **The consumer is idempotent.** Dedup on bucket + key + `sequencer`;
   duplicates become no-ops.
4. **Expect the `s3:TestEvent`.** Enabling a notification publishes one —
   its arrival is evidence the wiring works; its absence is a wiring
   failure. Poll for it; fail loudly if missing on first enable.
5. **Permissions are the #1 silent failure.** The S3 service principal
   needs `sqs:SendMessage` / `sns:Publish` / `lambda:InvokeFunction` on the
   target, scoped with an `aws:SourceAccount` condition (confused-deputy
   protection). `put-bucket-notification-configuration` validates the
   permission at PUT time — a rejected PUT usually means queue policy.
6. **No FIFO through the direct path.** SNS FIFO / SQS FIFO are not valid
   direct destinations; ordered consumption is EventBridge rule → SQS FIFO.
   Function/queue/topic must be in the bucket's Region; events ≤ 64 KB.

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
| S3 events not arriving | `s3:TestEvent` arrived on enable? → queue policy grants `sqs:SendMessage` to `s3.amazonaws.com` with `aws:SourceAccount` → prefix filter actually matches the key (**case-sensitive**) → queue and bucket in the same Region |
| Replication PENDING → FAILED | role policy: object-level actions on `bucket/*` — **the #1 cause**, fails with no error → rule carries `Priority` (V2 schema) → versioning on BOTH buckets → read `ReplicationStatus` via head-object. **After fixing: only NEW uploads replicate** — the failed object stays FAILED (re-upload it, or backfill via S3 Batch Operations) |
| Replication not even starting | rule's prefix/tag filter matches the object → replication role exists and trusts `s3.amazonaws.com` |
| Upload denied by policy | which Sid fired — Null-deny prefix match? `aws:SecureTransport`? (checksums cannot be policy-enforced — Finding 4) |
| Checksum missing or mismatched | `--checksum-mode ENABLED` on head-object? → multipart upload stores a **composite** of part checksums (download + re-hash, or Batch Ops) → single-part put-object carries the full-object hash |
| Validation can't find an object | event keys arrive **URL-encoded** (`batch%201`) — decode before matching |
| Cleanup "succeeded" but resources remain | count the resources; verify by effect — head-bucket 404, `NonExistentQueue`. **A just-deleted bucket can transiently still resolve for seconds — retry the check before declaring failure** |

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

Full error messages and diagnosis paths:
[references/verified-findings.md](references/verified-findings.md).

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
- Trusting notification-config acceptance as "wired" → the TestEvent (or
  first real event) is the evidence
- Embedding JSON objects into SQS attribute maps → stringify (Finding 3)
- Writing unversioned buckets → versioning is required for replication and
  cheap insurance for a landing zone
- Cleanup scripts that report success while deleting nothing → count
  resources after teardown
