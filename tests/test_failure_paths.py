"""Failure-path and hardening tests. Run in WSL (needs AWS creds + NAT enabled).

Usage:
  cd /mnt/d/DevOps/Projects/project2
  EP=$(cd infra/terraform && terraform output -raw api_endpoint)
  python3 tests/test_failure_paths.py "$EP"
"""
import json
import sys
import time
import urllib.error
import urllib.request
import uuid

import boto3
from botocore.exceptions import ClientError

REGION = "eu-north-1"
BASE = (sys.argv[1] if len(sys.argv) > 1 else "").rstrip("/")
assert BASE, "usage: test_failure_paths.py <api_endpoint>"

s3 = boto3.client("s3", region_name=REGION)
sfn = boto3.client("stepfunctions", region_name=REGION)
lam = boto3.client("lambda", region_name=REGION)
sqs = boto3.client("sqs", region_name=REGION)
OUT = {"tests": []}


def record(name, ok, detail=""):
    OUT["tests"].append({"test": name, "ok": bool(ok), "detail": str(detail)[:500]})
    print(f"[{'PASS' if ok else 'FAIL'}] {name} :: {detail}", flush=True)
    if not ok:
        raise AssertionError(f"{name}: {detail}")


def req(method, url, data=None, headers=None):
    body = None
    h = dict(headers or {})
    if data is not None:
        if isinstance(data, (dict, list)):
            body = json.dumps(data).encode()
            h.setdefault("Content-Type", "application/json")
        elif isinstance(data, str):
            body = data.encode()
        else:
            body = data
    r = urllib.request.Request(url, data=body, headers=h, method=method)
    try:
        with urllib.request.urlopen(r, timeout=120) as resp:
            return resp.status, resp.read()
    except urllib.error.HTTPError as e:
        return e.code, e.read()


def req_json(method, url, data=None, headers=None):
    status, body = req(method, url, data=data, headers=headers)
    try:
        parsed = json.loads(body.decode() or "{}")
    except Exception:
        parsed = {"raw": body[:500].decode(errors="replace")}
    return status, parsed


def poll_status(image_id, targets, timeout=240):
    deadline = time.time() + timeout
    last = None
    while time.time() < deadline:
        status, body = req_json("GET", f"{BASE}/images/{image_id}")
        last = body.get("status")
        if last in targets:
            return last, body
        time.sleep(5)
    return last, {}


def api_upload(image_bytes, filename, content_type):
    status, created = req_json("POST", f"{BASE}/uploads", {"filename": filename, "contentType": content_type})
    assert status == 200, created
    st, _ = req("PUT", created["uploadUrl"], data=image_bytes, headers={"Content-Type": content_type})
    assert st in (200, 204), st
    return created["imageId"], created


def get_jpg():
    with urllib.request.urlopen("https://picsum.photos/800/500.jpg", timeout=60) as resp:
        data = resp.read()
    assert data[:2] == b"\xff\xd8"
    return data


def main():
    print("BASE:", BASE)

    status, health = req_json("GET", f"{BASE}/health")
    record("health", status == 200 and health.get("ok") is True, health)

    # --- config discovered from AWS itself (no hardcoding) ---
    funcs = lam.list_functions()["Functions"]
    by_name = {f["FunctionName"]: f for f in funcs}
    dispatcher_name = next(n for n in by_name if n.endswith("-dispatcher"))
    mappings = lam.list_event_source_mappings(FunctionName=dispatcher_name)["EventSourceMappings"]
    assert mappings, "dispatcher has no SQS mapping"
    mapping_uuid = mappings[0]["UUID"]
    sm_arn = sfn.list_state_machines()["stateMachines"][0]["stateMachineArn"]
    queues = sqs.list_queues(QueueNamePrefix="imgpipe-")["QueueUrls"]
    queue_url = next(q for q in queues if q.endswith("imgpipe-dev-queue"))
    dlq_url = next(q for q in queues if q.endswith("imgpipe-dev-dlq"))
    print("dispatcher:", dispatcher_name, "mapping:", mapping_uuid)
    print("queue:", queue_url)
    print("dlq:", dlq_url)

    # purge queues of leftovers first (quiet: PurgeQueue is rate-limited to 1/60s)
    for q in (queue_url, dlq_url):
        try:
            sqs.purge_queue(QueueUrl=q)
        except ClientError as e:
            print("purge skipped:", str(e)[:160], flush=True)
    time.sleep(3)

    # --- 1. happy path ---
    jpg = get_jpg()
    image_id, created = api_upload(jpg, "happy.jpg", "image/jpeg")
    st, body = poll_status(image_id, {"COMPLETED", "FAILED"}, timeout=240)
    record("happy-path", st == "COMPLETED", f"imageId={image_id} status={st}")
    status, v = req_json("GET", f"{BASE}/images/{image_id}/variants")
    keys = (v.get("variants") or {})
    record("happy-variants", bool(keys.get("thumbnail") and keys.get("web")), v)
    sizes_before = {}
    for name in ("thumbnail", "web"):
        head = s3.head_object(Bucket=created["sourceBucket"].replace("source", "dest") if False else _dest_bucket(), Key=keys[name]["key"])
        sizes_before[name] = (head["ContentLength"], head["ETag"])
    happy_key = created["sourceKey"]
    happy_bucket = created["sourceBucket"]

    # --- 2. unsupported content type (direct to S3, bypass API) ---
    evil_id = uuid.uuid4().hex
    evil_key = f"uploads/{evil_id}/evil.txt"
    dest_bucket = _dest_bucket()
    src_bucket = _src_bucket(created)
    presigned = s3.generate_presigned_url("put_object", Params={"Bucket": src_bucket, "Key": evil_key, "ContentType": "text/plain"}, ExpiresIn=600)
    st_code, _ = req("PUT", presigned, data=b"hello not an image", headers={"Content-Type": "text/plain"})
    assert st_code in (200, 204), st_code
    st, body = poll_status(evil_id, {"FAILED", "PROCESSING", "COMPLETED", "PENDING"}, timeout=60)
    st, body = poll_status(evil_id, {"FAILED"}, timeout=240)
    record("unsupported-content-type-failed", st == "FAILED", f"imageId={evil_id} body={body}")

    # --- 3. invalid image bytes (jpeg content-type, garbage body) ---
    bad_id, _ = api_upload(b"this is definitely not a jpeg", "bad.jpg", "image/jpeg")
    st, body = poll_status(bad_id, {"FAILED"}, timeout=240)
    record("invalid-image-failed", st == "FAILED", f"imageId={bad_id}")

    # --- 4. oversized object (>10MB processor limit) ---
    big = b"\xff\xd8\xff\xe0" + b"\x00" * (11 * 1024 * 1024)
    big_id, _ = api_upload(big, "big.jpg", "image/jpeg")
    st, body = poll_status(big_id, {"FAILED"}, timeout=240)
    record("oversized-failed", st == "FAILED", f"imageId={big_id}")

    # --- 5. idempotency: re-run workflow for completed image ---
    exec_resp = sfn.start_execution(
        stateMachineArn=sm_arn,
        name=f"dup-{int(time.time())}"[:80],
        input=json.dumps({"imageId": image_id, "bucket": happy_bucket, "key": happy_key}),
    )
    exec_arn = exec_resp["executionArn"]
    deadline = time.time() + 180
    final = None
    while time.time() < deadline:
        desc = sfn.describe_execution(executionArn=exec_arn)
        final = desc["status"]
        if final in ("SUCCEEDED", "FAILED", "TIMED_OUT", "ABORTED"):
            break
        time.sleep(5)
    sizes_after = {}
    for name in ("thumbnail", "web"):
        head = s3.head_object(Bucket=dest_bucket, Key=keys[name]["key"])
        sizes_after[name] = (head["ContentLength"], head["ETag"])
    record("idempotent-rerun", final == "SUCCEEDED" and sizes_after == sizes_before,
           f"exec={final} sizes_same={sizes_after == sizes_before}")

    # --- 6. DLQ redrive: poison message with mapping disabled ---
    # Notes (learned live): update-event-source-mapping can throw ResourceInUse
    # while Enabling/Disabling (retry needed), and a Lambda poll already in flight
    # can grab the poison message before the mapping fully stops (settle 45s).
    def set_mapping(enabled, target):
        for _ in range(30):
            mm = lam.list_event_source_mappings(FunctionName=dispatcher_name)["EventSourceMappings"][0]
            if mm["State"] == target:
                return True
            try:
                lam.update_event_source_mapping(UUID=mapping_uuid, Enabled=enabled)
            except ClientError as e:
                print("mapping update retry:", str(e)[:160], flush=True)
            time.sleep(4)
        return lam.list_event_source_mappings(FunctionName=dispatcher_name)["EventSourceMappings"][0]["State"] == target

    marker = "poison-" + str(int(time.time()))
    try:
        assert set_mapping(False, "Disabled"), "could not disable dispatcher mapping"
        time.sleep(45)  # let any in-flight Lambda poll finish
        sqs.send_message(QueueUrl=queue_url, MessageBody=json.dumps({"Records": [{"s3": {}}], "marker": marker}))
        dlq_seen = False
        last_count = None
        for _ in range(15):
            resp = sqs.receive_message(QueueUrl=queue_url, MaxNumberOfMessages=1, WaitTimeSeconds=3, AttributeNames=["ApproximateReceiveCount"])
            msgs = resp.get("Messages") or []
            if msgs:
                last_count = msgs[0].get("Attributes", {}).get("ApproximateReceiveCount")
            attrs = sqs.get_queue_attributes(QueueUrl=dlq_url, AttributeNames=["ApproximateNumberOfMessages"])["Attributes"]
            if int(attrs.get("ApproximateNumberOfMessages", "0")) >= 1:
                dlq_seen = True
                break
            if msgs:
                sqs.change_message_visibility(QueueUrl=queue_url, ReceiptHandle=msgs[0]["ReceiptHandle"], VisibilityTimeout=0)
            time.sleep(1)
        record("dlq-redrive", dlq_seen, f"marker={marker} lastReceiveCount={last_count}")
        resp = sqs.receive_message(QueueUrl=dlq_url, MaxNumberOfMessages=1, WaitTimeSeconds=3)
        if resp.get("Messages"):
            print("DLQ message body:", resp["Messages"][0]["Body"][:300])
            assert marker in resp["Messages"][0]["Body"]
            sqs.delete_message(QueueUrl=dlq_url, ReceiptHandle=resp["Messages"][0]["ReceiptHandle"])
    finally:
        set_mapping(True, "Enabled")
    m = lam.list_event_source_mappings(FunctionName=dispatcher_name)["EventSourceMappings"][0]
    record("mapping-reenabled", m.get("State") in ("Enabled", "Enabling"), m.get("State"))

    print("\n===SUMMARY===")
    print(json.dumps(OUT, indent=2))
    print("ALL_TESTS_OK")


def _dest_bucket():
    buckets = s3.list_buckets()["Buckets"]
    return next(b["Name"] for b in buckets if "imgpipe" in b["Name"] and "dest" in b["Name"])


def _src_bucket(created):
    return created["sourceBucket"]


if __name__ == "__main__":
    main()
