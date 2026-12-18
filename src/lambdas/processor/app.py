import json
import os
import io
from datetime import datetime, timezone

import boto3
from PIL import Image, ImageDraw, ImageFont

s3 = boto3.client("s3")
ddb = boto3.client("dynamodb")
sns = boto3.client("sns")

TABLE_NAME = os.environ["TABLE_NAME"]
DEST_BUCKET = os.environ["DEST_BUCKET"]
SNS_TOPIC_ARN = os.environ["SNS_TOPIC_ARN"]
WATERMARK_TEXT = os.environ.get("WATERMARK_TEXT", "imgpipe")
MAX_DIMENSION = int(os.environ.get("MAX_DIMENSION", "4096"))
MAX_BYTES = int(os.environ.get("MAX_BYTES", str(10 * 1024 * 1024)))

SUPPORTED_CONTENT_TYPES = {
    "image/jpeg": "JPEG",
    "image/png": "PNG",
    "image/webp": "WEBP",
}


def _utc_now():
    return datetime.now(timezone.utc).isoformat()


def _ddb_update(image_id, status=None, attrs=None, error=None):
    names = {}
    values = {":u": {"S": _utc_now()}}
    expr_parts = ["updatedAt=:u"]
    if status:
        names["#s"] = "status"
        values[":s"] = {"S": status}
        expr_parts.append("#s=:s")
    for k, v in (attrs or {}).items():
        key_name = f"#k_{k}"
        val_name = f":v_{k}"
        names[key_name] = k
        if isinstance(v, str):
            values[val_name] = {"S": v}
        elif isinstance(v, (int, float)):
            values[val_name] = {"N": str(v)}
        elif isinstance(v, bool):
            values[val_name] = {"BOOL": v}
        elif isinstance(v, (dict, list)):
            values[val_name] = {"S": json.dumps(v)}
        else:
            values[val_name] = {"S": str(v)}
        expr_parts.append(f"{key_name}={val_name}")
    if error:
        values[":err"] = {"S": str(error)[:1000]}
        expr_parts.append("lastError=:err")

    kwargs = {
        "TableName": TABLE_NAME,
        "Key": {"imageId": {"S": image_id}},
        "UpdateExpression": "SET " + ", ".join(expr_parts),
        "ExpressionAttributeValues": values,
    }
    if names:
        kwargs["ExpressionAttributeNames"] = names
    ddb.update_item(**kwargs)


def _get_item(image_id):
    resp = ddb.get_item(TableName=TABLE_NAME, Key={"imageId": {"S": image_id}})
    return resp.get("Item")


def _put_png(bucket, key, image, image_id, variant, extra_meta=None):
    buf = io.BytesIO()
    img = image.convert("RGBA") if "A" in image.getbands() else image.convert("RGB")
    img.save(buf, format="PNG", optimize=True)
    body = buf.getvalue()
    meta = {"imageId": image_id, "variant": variant}
    if extra_meta:
        meta.update({k: str(v) for k, v in extra_meta.items()})
    s3.put_object(Bucket=bucket, Key=key, Body=body, ContentType="image/png", Metadata=meta)
    return {"bucket": bucket, "key": key, "width": img.size[0], "height": img.size[1], "contentType": "image/png", "bytes": len(body)}


def _get_image(bucket, key):
    obj = s3.get_object(Bucket=bucket, Key=key)
    body = obj["Body"].read()
    img = Image.open(io.BytesIO(body))
    img.load()
    return img


def handle_validate(event, context):
    image_id = event["imageId"]
    bucket = event.get("bucket") or event.get("sourceBucket")
    key = event.get("key") or event.get("sourceKey")

    item = _get_item(image_id)
    if item and item.get("status", {}).get("S") == "COMPLETED" and item.get("processed", {}).get("S"):
        processed = json.loads(item["processed"]["S"])
        return {**event, "bucket": bucket, "key": key, "idempotent": True, "processed": processed, "status": "COMPLETED"}

    _ddb_update(image_id, status="PROCESSING", attrs={
        "sourceBucket": bucket,
        "sourceKey": key,
        "startedAt": _utc_now(),
    })

    head = s3.head_object(Bucket=bucket, Key=key)
    size = int(head.get("ContentLength", 0))
    content_type = (head.get("ContentType") or "").lower().split(";")[0].strip()
    if content_type not in SUPPORTED_CONTENT_TYPES:
        raise ValueError(f"Unsupported content type: {content_type or 'unknown'}")
    if size <= 0 or size > MAX_BYTES:
        raise ValueError(f"Invalid object size: {size} bytes (max {MAX_BYTES})")

    img = _get_image(bucket, key)
    try:
        width, height = img.size
        fmt = img.format
    finally:
        img.close()

    if width <= 0 or height <= 0 or width > MAX_DIMENSION or height > MAX_DIMENSION:
        raise ValueError(f"Invalid or too-large dimensions: {width}x{height}")

    _ddb_update(image_id, status="PROCESSING", attrs={
        "contentType": content_type,
        "originalSizeBytes": size,
        "originalWidth": width,
        "originalHeight": height,
        "originalFormat": fmt or SUPPORTED_CONTENT_TYPES[content_type],
    })

    return {
        "imageId": image_id,
        "bucket": bucket,
        "key": key,
        "contentType": content_type,
        "original": {"width": width, "height": height, "sizeBytes": size, "format": fmt},
        "idempotent": False,
    }


def _resize_max(image: Image.Image, max_dim: int) -> Image.Image:
    out = image.copy()
    out.thumbnail((max_dim, max_dim))
    return out


def handle_resize(event, context):
    if event.get("idempotent"):
        return event
    image_id = event["imageId"]
    bucket = event["bucket"]
    key = event["key"]

    img = _get_image(bucket, key)
    try:
        base = img.convert("RGBA") if img.mode in ("P", "LA", "RGBA") else img.convert("RGB")
        variants = {}
        for name, max_dim in [("thumbnail", 200), ("web", 1024)]:
            resized = _resize_max(base, max_dim)
            out_key = f"tmp/{image_id}/resized/{name}.png"
            variants[name] = _put_png(DEST_BUCKET, out_key, resized, image_id, name, {"stage": "resized"})
    finally:
        img.close()

    _ddb_update(image_id, status="PROCESSING", attrs={"resizedAt": _utc_now(), "resizedVariants": {k: v["key"] for k, v in variants.items()}})
    return {**event, "resized": variants}


def _apply_watermark(img: Image.Image, text: str) -> Image.Image:
    base = img.convert("RGBA")
    overlay = Image.new("RGBA", base.size, (0, 0, 0, 0))
    draw = ImageDraw.Draw(overlay)
    font = ImageFont.load_default()
    margin = 12
    bbox = draw.textbbox((0, 0), text, font=font)
    tw, th = bbox[2] - bbox[0], bbox[3] - bbox[1]
    x = max(margin, base.size[0] - tw - margin)
    y = max(margin, base.size[1] - th - margin)
    draw.text((x + 1, y + 1), text, font=font, fill=(0, 0, 0, 120))
    draw.text((x, y), text, font=font, fill=(255, 255, 255, 170))
    return Image.alpha_composite(base, overlay)


def handle_watermark(event, context):
    if event.get("idempotent"):
        return event
    image_id = event["imageId"]
    resized = event["resized"]
    watermarked = {}
    for name, meta in resized.items():
        img = _get_image(meta["bucket"], meta["key"])
        try:
            wm = _apply_watermark(img, WATERMARK_TEXT)
            out_key = f"tmp/{image_id}/watermarked/{name}.png"
            watermarked[name] = _put_png(DEST_BUCKET, out_key, wm, image_id, name, {"stage": "watermarked"})
        finally:
            img.close()

    _ddb_update(image_id, status="PROCESSING", attrs={"watermarkedAt": _utc_now(), "watermarkedVariants": {k: v["key"] for k, v in watermarked.items()}})
    return {**event, "watermarked": watermarked}


def handle_store(event, context):
    image_id = event["imageId"]
    if event.get("idempotent"):
        return {"imageId": image_id, "status": "COMPLETED", "processed": event.get("processed", {}), "sourceBucket": event.get("bucket"), "sourceKey": event.get("key")}

    watermarked = event["watermarked"]
    stored = {}
    for name, meta in watermarked.items():
        final_key = f"processed/{image_id}/{name}.png"
        copy_source = {"Bucket": meta["bucket"], "Key": meta["key"]}
        s3.copy_object(Bucket=DEST_BUCKET, Key=final_key, CopySource=copy_source, ContentType="image/png", MetadataDirective="REPLACE", Metadata={"imageId": image_id, "variant": name, "stage": "final"})
        head = s3.head_object(Bucket=DEST_BUCKET, Key=final_key)
        stored[name] = {
            "bucket": DEST_BUCKET,
            "key": final_key,
            "width": meta["width"],
            "height": meta["height"],
            "contentType": "image/png",
            "bytes": int(head.get("ContentLength", meta.get("bytes", 0))),
        }

    _ddb_update(image_id, status="COMPLETED", attrs={
        "processedBucket": DEST_BUCKET,
        "processed": stored,
        "variantKeys": {k: v["key"] for k, v in stored.items()},
        "completedAt": _utc_now(),
    })

    return {
        "imageId": image_id,
        "status": "COMPLETED",
        "processed": stored,
        "sourceBucket": event.get("bucket"),
        "sourceKey": event.get("key"),
    }


def handle_mark_failed(event, context):
    image_id = event.get("imageId") or "unknown"
    err = event.get("error") or event.get("Error") or "UnknownError"
    cause = event.get("cause") or event.get("Cause") or ""
    message = f"{err}: {cause}".strip(": ")

    if image_id != "unknown":
        try:
            _ddb_update(image_id, status="FAILED", error=message, attrs={"failedAt": _utc_now()})
        except Exception as e:
            print(json.dumps({"warn": "failed to update ddb", "error": str(e), "imageId": image_id}))

    sns.publish(
        TopicArn=SNS_TOPIC_ARN,
        Subject="imgpipe processing failed",
        Message=json.dumps({
            "imageId": image_id,
            "status": "FAILED",
            "error": err,
            "cause": cause[:1000],
            "sourceBucket": event.get("bucket") or event.get("sourceBucket"),
            "sourceKey": event.get("key") or event.get("sourceKey"),
            "at": _utc_now(),
        }, default=str)[:240000],
    )
    return {"imageId": image_id, "status": "FAILED", "error": err, "cause": cause}


def handle_notify_success(event, context):
    image_id = event["imageId"]
    msg = {"imageId": image_id, "status": event.get("status", "COMPLETED"), "processed": event.get("processed", {}), "at": _utc_now()}
    sns.publish(TopicArn=SNS_TOPIC_ARN, Subject="imgpipe processing completed", Message=json.dumps(msg, default=str)[:240000])
    return event


TASKS = {
    "validate": handle_validate,
    "resize": handle_resize,
    "watermark": handle_watermark,
    "store": handle_store,
    "mark_failed": handle_mark_failed,
    "notify_success": handle_notify_success,
}


def handler(event, context):
    task = event.get("task")
    payload = event.get("payload")
    if task and isinstance(payload, dict):
        return TASKS[task](payload, context)
    if task in TASKS:
        return TASKS[task](event, context)
    raise ValueError(f"Missing or unknown task. Expected one of: {', '.join(TASKS)}")