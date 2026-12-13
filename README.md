# s3-landing-bucket-pipeline

**An event-driven S3 landing-bucket pipeline for managed-file-transfer validation — idempotent, effect-verified, and teardown-clean. Pure bash + AWS CLI.**

When external partners drop files into an S3 landing bucket, the operational questions are always the same: *did everything arrive? is it intact? where's the record?* The manual answer is someone checking the bucket every morning. This project is the automated answer: the bucket itself announces arrivals, the manifest's arrival triggers validation, and every batch ends in a machine-readable transfer record.

```mermaid
flowchart LR
    P["Partner upload"] --> D["data files"]
    P --> M["MANIFEST.sha256<br/>(uploaded last — the batch marker)"]
    D --> S3[("S3 landing bucket<br/>partner/study/batch/")]
    M --> S3
    S3 -->|"s3:ObjectCreated:*<br/>prefix filter"| Q["SQS queue"]
    Q -->|"poll, dedup, delete"| C["consumer"]
    C -->|"key ends with MANIFEST?"| V["validation sweep:<br/>head-object × ChecksumSHA256"]
    V -->|"pass"| R["transfer record<br/>(JSON + MD)"]
    V -->|"mismatch / missing / zero-byte"| I["incident path"]
```

## The stack

`landing-stack.sh` manages the whole lifecycle as idempotent subcommands:

| Command | What it does |
|---|---|
| `provision` | Landing bucket: versioning, SSE-S3 + Bucket Key (SSE-C blocked), bucket policy (HTTPS-only deny + a Null-condition deny pattern), lifecycle rule aborting stale multipart uploads |
| `notify` | SQS queue + least-privilege queue policy (S3 service principal, `aws:SourceAccount`-scoped) + S3 event notification with prefix filter — then **polls for the `s3:TestEvent`** as evidence the wiring actually works |
| `simulate` | Uploads a test batch: data files first, `MANIFEST.sha256` **last** (single-part `put-object`, so S3's stored checksums match full-object SHA-256) |
| `consume` | Queue-polling consumer: URL-decodes keys, **deduplicates by event `sequencer`**, runs the head-object validation sweep on manifest arrival, writes a GxP-shaped transfer record (JSON + MD) |
| `status` | Bucket / queue / notification / record overview |
| `verify` | **Regression gate** — asserts observable *effects*, not exit codes |
| `teardown` | Unwires notifications, deletes queue, deletes every object version + delete marker, removes the bucket — then verifies it's all actually gone |

```bash
./landing-stack.sh provision
./landing-stack.sh notify
./landing-stack.sh simulate
CONSUME_SECONDS=90 ./landing-stack.sh consume
./landing-stack.sh verify      # exits 0 only if every effect assertion holds
./landing-stack.sh teardown
```

## Why the manifest is the trigger

S3 event notifications are **at-least-once and unordered** (per the S3 User Guide — and observed live: during the verified run, the manifest's arrival event reached the queue *before the last data file's*). So the design never depends on event order:

- **The manifest is the batch-complete marker.** Validation triggers on its arrival, not on data-file events.
- **Validation reads object state** (`head-object`), not event history — late events are harmless.
- **The consumer is idempotent.** Duplicate events (at-least-once delivery) hit a dedup marker keyed on `sequencer` and become no-ops.
- **A `s3:TestEvent` is expected the moment a notification is enabled** — its arrival is evidence; its absence is a wiring failure, surfaced loudly.

## The regression gate: effects, not exit codes

Every phase ends by asserting observable state: versioning is `Enabled`, the policy carries both SIDs, the queue policy is account-scoped, the notification really points at the queue with the right prefix, the transfer record exists and says `PASS`. `verify` exits non-zero if *any* assertion fails — usable as a CI gate:

```text
== Regression gate — asserting observable effects ==
  OK: GATE PASS: landing bucket exists
  OK: GATE PASS: versioning enabled
  ...
  OK: GATE PASS: transfer record written (consume ran)
  assertions passed: 11 / 11
  OK: REGRESSION GATE: ALL GREEN
```

The rule behind it: **an exit code 0 is a claim; the observed effect is the evidence.** The same rule is why teardown ends with `head-bucket` returning 404 and `get-queue-url` returning `NonExistentQueue` — deletion *verified*, not assumed.

## Findings — current AWS API shapes that bit, verified live (2026-12)

Documented here because each one cost a live run to discover:

1. **`--bucket-namespace account-regional` requires a bucket-name suffix.** `CreateBucket` rejects a bare name with `InvalidNamespaceHeader` — the name must end `-[accountId]-[region]-an`. (Deterministic suffix, so provisioning stays idempotent.)
2. **`BlockedEncryptionTypes` is an object, not a flat list.** `PutBucketEncryption` expects `{"EncryptionType": ["SSE-C"]}` (enum `NONE|SSE-C`) — the wire shape differs from several documentation examples. Diagnosed via `aws s3api put-bucket-encryption --generate-cli-skeleton`, which prints the model's own truth.
3. **SQS `Attributes.Policy` must be a stringified JSON string**, not a nested object — `SetQueueAttributes` ParamValidation rejects non-string values. `jq -n --rawfile policy p.json '{Policy: $policy}'` does it.
4. **S3 bucket policies have no checksum condition keys.** An empirical sweep of five candidate keys (`s3:x-amz-checksum-sha256`, `-algorithm`, sdk variant, `-type`, trailer) — all rejected, with `s3:x-amz-storage-class` as the validating control. Checksum enforcement **cannot** be policy-based; the validation layer is the enforcement point. (This is why the pipeline validates on arrival instead of "enforcing at the door.")

Plus the behavioral one: **unordered delivery is real** — seen within six events on a quiet bucket.

## Repo contents

| File | What it is |
|---|---|
| `landing-stack.sh` | The pipeline manager — the seven subcommands above (~600 lines) |
| `s3-lab.sh` | The primitives lab it grew out of: versioned buckets, Null-deny policy demo, same-region replication, manifest validation, deliberate breakage, 8-assertion gate |
| `aws-cost-check.sh` | Daily cost dead-man's switch: Cost Explorer API → log + desktop alert at threshold; a missing data point is an error, never a silent pass |
| `.agents/skills/` | **Ships as an Agent Skill** — see below |

## Requirements & cost

- AWS CLI v2, `jq`, `python3`, `xxd`
- Credentials with S3/SQS/IAM permissions (see each script's header)
- Cost of a full cycle: pennies — a few MB of S3 for minutes plus SQS free tier; teardown returns the account to zero

## Ships as an Agent Skill

The pipeline patterns, the discipline, and the verified findings are also
packaged as an [Agent Skills](https://agentskills.io/specification)-format
skill at `.agents/skills/aws-s3-data-transfer/` — auto-discovered by AI
coding agents (pi, Claude Code, Codex) when working inside this repo. To
install it globally:

```bash
cp -r .agents/skills/aws-s3-data-transfer ~/.agents/skills/
```

## License

MIT — see [LICENSE](LICENSE).
