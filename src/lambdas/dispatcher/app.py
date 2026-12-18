import json
import os
import urllib.parse
import boto3
from datetime import datetime, timezone

sfn = boto3.client("stepfunctions")
ddb = boto3.client("dynamodb")

TABLE_NAME = os.environ["TABLE_NAME"]
STATE_MACHINE_ARN = os.environ["STATE_MACHINE_ARN"]


def _utc_now():
    return datetime.now(timezone.utc).isoformat()


def _derive_image_id(key: str) -> str:
    # Expected: uploads/<imageId>/<filename>
    parts = key.split("/")
    if len(parts) >= 3 and parts[0] == "uploads":
        return parts[1]
    # Fallback: stable-ish id from key
    safe = key.replace("/", "_")
    return safe.rsplit(".", 1)[0][:80]


def _mark_status(image_id: str, status: str, source_bucket: str, source_key: str, execution_arn: str = None, error: str = None):
    expr = "SET #s=:s, updatedAt=:u, sourceBucket=:b, sourceKey=:k"
    names = {"#s": "status"}
    values = {
        ":s": {"S": status},
        ":u": {"S": _utc_now()},
        ":b": {"S": source_bucket},
        ":k": {"S": source_key},
    }
    if execution_arn:
        expr += ", executionArn=:e"
        values[":e"] = {"S": execution_arn}
    if error:
        expr += ", lastError=:err"
        values[":err"] = {"S": error[:1000]}
    ddb.update_item(
        TableName=TABLE_NAME,
        Key={"imageId": {"S": image_id}},
        UpdateExpression=expr,
        ExpressionAttributeNames=names,
        ExpressionAttributeValues=values,
    )


def handler(event, context):
    batch_item_failures = []

    for record in event.get("Records", []):
        msg_id = record.get("messageId")
        try:
            body = json.loads(record.get("body", "{}"))
            # S3 test event or unexpected message
            if body.get("Event") == "s3:TestEvent":
                continue

            for s3rec in body.get("Records", []):
                bucket = s3rec["s3"]["bucket"]["name"]
                key = urllib.parse.unquote_plus(s3rec["s3"]["object"]["key"])
                image_id = _derive_image_id(key)

                execution_name = f"img-{image_id}-{int(datetime.now(timezone.utc).timestamp())}"[:80]
                execution_name = "".join(ch if ch.isalnum() or ch in "-_" else "-" for ch in execution_name)

                payload = {
                    "imageId": image_id,
                    "bucket": bucket,
                    "key": key,
                    "sourceBucket": bucket,
                    "sourceKey": key,
                    "status": "PROCESSING",
                    "requestedAt": _utc_now(),
                }

                # Mark PROCESSING (idempotent-ish upsert)
                _mark_status(image_id, "PROCESSING", bucket, key)

                resp = sfn.start_execution(
                    stateMachineArn=STATE_MACHINE_ARN,
                    name=execution_name,
                    input=json.dumps(payload),
                )

                _mark_status(image_id, "PROCESSING", bucket, key, execution_arn=resp["executionArn"])
                print(json.dumps({"ok": True, "imageId": image_id, "executionArn": resp["executionArn"], "key": key}))

        except Exception as e:
            print(json.dumps({"ok": False, "messageId": msg_id, "error": str(e)}))
            if msg_id:
                batch_item_failures.append({"itemIdentifier": msg_id})

    # Partial batch failure reporting for SQS-Lambda
    return {"batchItemFailures": batch_item_failures}