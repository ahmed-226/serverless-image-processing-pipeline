# Serverless Image Processing Pipeline (S3, SQS & Lambda)

A serverless, event-driven image-processing pipeline built with Terraform on AWS
(`eu-north-1`): upload an image → SQS decoupling → Step Functions workflow →
resize + watermark (Pillow Lambda Layer) → private S3 destination → metadata in
DynamoDB → SNS notifications, with delivery via pre-signed URLs or optional CloudFront.

## Solution architecture

![Full solution architecture](docs/architecture.png)

Custom-network detail:

![Custom network](docs/network.png)

Editable sources: `docs/architecture.drawio`, `docs/network.drawio` (AWS icons).

### How a request flows

1. `POST /uploads` (API Gateway HTTP API → API Lambda) validates the content type
   (JPEG/PNG/WebP only), creates a DynamoDB record (`PENDING`, keyed by a UUID
   `imageId`), and returns a **pre-signed S3 PUT URL** (1 h) for
   `uploads/<imageId>/<filename>`.
2. The client uploads directly to the S3 source bucket (never through Lambda).
3. S3 `ObjectCreated` event → **SQS queue** (decoupling/retry buffer) → dispatcher
   Lambda (in the custom VPC) marks the record `PROCESSING` and starts the
   **Step Functions** `Validate → Resize → Watermark → Store → NotifySuccess`
   workflow (`Catch → MarkFailed` on any error).
4. The processor Lambda (Pillow Layer) validates size/type/dimensions, writes
   `thumbnail` (200 px) and `web` (1024 px) PNGs, watermarks them, stores finals at
   `processed/<imageId>/*.png` in the **private** destination bucket, updates
   DynamoDB to `COMPLETED`, and publishes an SNS notification
   (`FAILED` + error on the failure path).
5. `GET /images/{id}` returns metadata/status; `GET /images/{id}/variants` returns
   **pre-signed GET URLs** (1 h) once `COMPLETED` (poll-friendly `PENDING/PROCESSING`
   responses while running). With CloudFront enabled it returns CloudFront URLs instead.
6. Poison messages that exceed SQS receive count (3) are redriven to the **DLQ**;
   CloudWatch alarms (DLQ depth, Lambda errors, SFN failures) publish to the alerts SNS topic.


## Prerequisites

- Linux/WSL environment with `aws` (v2), `terraform` (≥1.6), `docker`, `python3`.
- AWS credentials for an account in `eu-north-1` (`aws sts get-caller-identity` works);
  MFA enabled on root + IAM user (manual console step).
- `build/pillow-layer.zip` built before planning (`layer.tf` hashes the file; missing file = plan error).

## Deployment

All commands from the repo root:

```bash
# 1. Build the Pillow layer (Docker, Lambda Python 3.12 image)
./infra/build-pillow-layer.sh

# 2. Configure variables (email is required for budget + SNS email subscriptions)
cd infra/terraform
cp terraform.tfvars.example terraform.tfvars   # then edit: alert_email, enable_nat_gateway=true for first test, enable_cloudfront=false

# 3. Deploy the single stack
terraform init
terraform fmt -check -recursive && terraform validate
terraform plan
terraform apply            # ~87 resources; NAT + endpoints take a few minutes
EP=$(terraform output -raw api_endpoint); echo "$EP"

# 4. Confirm the SNS subscription emails (alerts + notifications topics) in your inbox —
#    publishing works regardless, but no email is delivered until confirmed.
```

**Cost steady-state:** after testing, set `enable_nat_gateway = false` in
`terraform.tfvars` and `terraform apply` (destroys NAT + EIP). The pipeline
(dispatcher/processor in the VPC) needs NAT **on** for a full run — flip it back
to `true` before re-running tests. API `GET` calls work either way (API Lambda is
outside the VPC). Keep the $5/mo AWS Budget (created from `alert_email`) as a guardrail.

## API usage

```bash
EP=$(cd infra/terraform && terraform output -raw api_endpoint)

# 1) Request an upload URL
curl -s -X POST "$EP/uploads" -H 'Content-Type: application/json' \
  -d '{"filename":"photo.jpg","contentType":"image/jpeg"}'
# -> {"imageId":"…","status":"PENDING","uploadUrl":"https://…","headers":{"Content-Type":"image/jpeg"},…}

# 2) Upload directly to S3 with the returned URL (Content-Type header MUST match the signed value)
curl -T photo.jpg -H 'Content-Type: image/jpeg' "<uploadUrl>"

# 3) Poll status / variants (PENDING -> PROCESSING -> COMPLETED, then presigned GET URLs)
curl -s "$EP/images/<imageId>"
curl -s "$EP/images/<imageId>/variants"

# 4) Download a variant
curl -o web.png "<url-from-step-3>"
```

Errors: unsupported content type → `400`, unknown image → `404`, unknown route → `404`.
`GET /health` returns `{"ok": true, "service": "imgpipe-api"}`.

## Testing

```bash
# API happy-path E2E (health, 400/404, presigned PUT, pipeline, presigned GET downloads)
python3 tests/test_api_e2e.py "$(cd infra/terraform && terraform output -raw api_endpoint)"

# Failure-path suite (requires NAT on): happy path, unsupported type, invalid bytes,
# oversized >10 MB, idempotent re-run, DLQ redrive (9 checks)
python3 tests/test_failure_paths.py "$(cd infra/terraform && terraform output -raw api_endpoint)"
```

All checks pass against a live deployment (alarm actions, SFN ERROR logs with
failure causes, and security checks included).

Observability quick checks:

```bash
aws cloudwatch describe-alarms --region eu-north-1 \
  --query 'MetricAlarms[].{Name:AlarmName,State:StateValue}' --output table
aws logs tail /aws/stepfunctions/imgpipe-dev-workflow --region eu-north-1 --since 30m
aws logs tail /aws/lambda/imgpipe-dev-processor --region eu-north-1 --since 30m
```

## CloudFront (optional)

Processed images are served by default through short-lived pre-signed S3 GET
URLs (the destination bucket stays private). For global caching, the stack also
includes an optional CloudFront distribution in `infra/terraform/cloudfront.tf`
(Origin Access Control with SigV4 signing, PriceClass_100, HTTPS default
certificate, bucket policy allowing only this distribution on `processed/*`;
the API Lambda switches variant URLs to CloudFront when `CLOUDFRONT_DOMAIN` is set).
It is disabled by default (`enable_cloudfront=false`); enable it per deployment:

```bash
cd infra/terraform
terraform apply -var='enable_cloudfront=true'
# wait until deployed: aws cloudfront get-distribution --id <id>  (Status: Deployed)
# then GET /images/<completed-id>/variants returns delivery=cloudfront URLs
```

Trade-off when enabled: CloudFront URLs are public to anyone who knows the key
(keys contain an unguessable UUID imageId); pre-signed delivery remains the
more private default.

## Troubleshooting

- **`terraform destroy` stalls / partial state** — buckets are `force_destroy=false`;
  empty both buckets first or deletion fails mid-destroy (recovery is fine:
  `terraform plan` shows the reconcile; orphaned detached ENIs may need a few
  minutes or manual deletion before VPC/subnet deletion).
- **`PurgeQueueInProgress`** — SQS purge is rate-limited (1/60 s per queue); delete
  messages by receipt handle in tests instead.
- **Event-source-mapping `ResourceInUseException`** — retry `update` until the
  target state; settle ~45 s after `Disabled` before sending test poison messages
  (an in-flight Lambda poll can still grab them).
- **Step Functions logging `not authorized to access the Log Destination`** —
  delivery actions need `Resource="*"` (documented AWS pattern), destination ARN
  needs the `:*` qualifier, serialize with `depends_on`, allow IAM propagation time.
- **Dispatcher stalls with NAT off** — expected: VPC Lambdas need NAT for non-S3/DynamoDB
  AWS APIs (Step Functions/SNS/Logs). Re-enable NAT for pipeline tests.
- **Missing `build/pillow-layer.zip`** — run `./infra/build-pillow-layer.sh` first.

## Cleanup

```bash
cd infra/terraform
# 1) Empty both buckets (source + destination, incl. versions) — required, see above
aws s3 rm s3://$(terraform output -raw source_bucket_name) --recursive --region eu-north-1
aws s3 rm s3://$(terraform output -raw destination_bucket_name) --recursive --region eu-north-1
# 2) Destroy the stack (NAT/EIP, endpoints, Lambdas, SFN, API, queues, table, VPC, IAM…)
terraform destroy
# 3) Verify: no imgpipe buckets/VPC (except default)/EIPs/Lambdas/queues/tables/topics remain;
#    give detached ENIs a few minutes to disappear if VPC deletion was retried.
```