import json
import os
import re
import uuid
from datetime import datetime, timezone
from decimal import Decimal

import boto3

s3 = boto3.client("s3")
dynamodb = boto3.resource("dynamodb")

TABLE_NAME = os.environ["TABLE_NAME"]
SOURCE_BUCKET = os.environ["SOURCE_BUCKET"]
DEST_BUCKET = os.environ["DEST_BUCKET"]
UPLOADS_PREFIX = os.environ.get("UPLOADS_PREFIX", "uploads/")
PRESIGN_TTL_SECONDS = int(os.environ.get("PRESIGN_TTL_SECONDS", "3600"))
# When a CloudFront distribution fronts the destination bucket, variants
# are delivered via CloudFront URLs. Empty (default/blocked account) = presigned S3.
CLOUDFRONT_DOMAIN = os.environ.get("CLOUDFRONT_DOMAIN", "").strip()

table = dynamodb.Table(TABLE_NAME)

ALLOWED_CONTENT_TYPES = {"image/jpeg", "image/png", "image/webp"}
EXT_TO_CONTENT_TYPE = {
    ".jpg": "image/jpeg",
    ".jpeg": "image/jpeg",
    ".png": "image/png",
    ".webp": "image/webp",
}

CORS_HEADERS = {
    "Access-Control-Allow-Origin": "*",
    "Access-Control-Allow-Headers": "Content-Type,Authorization,X-Amz-Date,X-Api-Key,X-Amz-Security-Token",
    "Access-Control-Allow-Methods": "GET,POST,OPTIONS",
}


def _utc_now():
    return datetime.now(timezone.utc).isoformat()


def _response(status_code, body):
    return {
        "statusCode": status_code,
        "headers": {**CORS_HEADERS, "Content-Type": "application/json"},
        "body": json.dumps(body, default=str),
    }


def _jsonable(value):
    if isinstance(value, Decimal):
        if value == int(value):
            return int(value)
        return float(value)
    if isinstance(value, dict):
        return {k: _jsonable(v) for k, v in value.items()}
    if isinstance(value, list):
        return [_jsonable(v) for v in value]
    return value


def _maybe_json(value):
    """Processor stores processed/variantKeys as JSON strings in DynamoDB; parse them."""
    if isinstance(value, str) and value.strip()[:1] in ("{", "["):
        try:
            return json.loads(value)
        except json.JSONDecodeError:
            return value
    return value


def _sanitize_filename(filename):
    base = os.path.basename(str(filename or "image.jpg").replace("\\", "/"))
    safe = re.sub(r"[^A-Za-z0-9._-]", "_", base).strip("._")
    if not safe:
        safe = "image.jpg"
    return safe[:128]


def _guess_content_type(filename, content_type):
    ct = (content_type or "").lower().split(";")[0].strip()
    if ct:
        return ct
    ext = os.path.splitext(filename)[1].lower()
    return EXT_TO_CONTENT_TYPE.get(ext, "")


def handle_post_uploads(event):
    try:
        raw = event.get("body") or "{}"
        if event.get("isBase64Encoded"):
            import base64

            raw = base64.b64decode(raw).decode("utf-8")
        body = json.loads(raw) if isinstance(raw, str) else (raw or {})
    except json.JSONDecodeError:
        return _response(400, {"error": "Request body must be valid JSON"})

    filename = _sanitize_filename(body.get("filename") or "image.jpg")
    content_type = _guess_content_type(filename, body.get("contentType") or body.get("content_type"))

    if content_type not in ALLOWED_CONTENT_TYPES:
        return _response(
            400,
            {
                "error": "Unsupported content type",
                "allowedContentTypes": sorted(ALLOWED_CONTENT_TYPES),
                "received": content_type or None,
            },
        )

    image_id = uuid.uuid4().hex
    key = f"{UPLOADS_PREFIX}{image_id}/{filename}"
    now = _utc_now()

    table.put_item(
        Item={
            "imageId": image_id,
            "status": "PENDING",
            "sourceBucket": SOURCE_BUCKET,
            "sourceKey": key,
            "contentType": content_type,
            "originalFilename": filename,
            "createdAt": now,
            "updatedAt": now,
        }
    )

    upload_url = s3.generate_presigned_url(
        "put_object",
        Params={"Bucket": SOURCE_BUCKET, "Key": key, "ContentType": content_type},
        ExpiresIn=PRESIGN_TTL_SECONDS,
    )

    return _response(
        200,
        {
            "imageId": image_id,
            "status": "PENDING",
            "uploadUrl": upload_url,
            "method": "PUT",
            "headers": {"Content-Type": content_type},
            "expiresInSeconds": PRESIGN_TTL_SECONDS,
            "sourceBucket": SOURCE_BUCKET,
            "sourceKey": key,
            "contentType": content_type,
        },
    )


def _get_image_item(image_id):
    resp = table.get_item(Key={"imageId": image_id})
    return resp.get("Item")


def handle_get_image(image_id):
    item = _get_image_item(image_id)
    if not item:
        return _response(404, {"error": "Image not found", "imageId": image_id})
    return _response(200, _jsonable(item))


def handle_get_variants(image_id):
    item = _get_image_item(image_id)
    if not item:
        return _response(404, {"error": "Image not found", "imageId": image_id})

    status = item.get("status", "UNKNOWN")
    base = {"imageId": image_id, "status": status}

    if status != "COMPLETED":
        base.update({"completed": False, "variants": {}})
        if item.get("lastError"):
            base["error"] = item["lastError"]
        return _response(200, base)

    processed = _maybe_json(item.get("processed")) or {}
    variant_keys = _maybe_json(item.get("variantKeys")) or {}

    # Primary source: variantKeys; fallback: keys inside processed; last resort: known keys.
    keys = {}
    if isinstance(variant_keys, dict):
        keys.update(variant_keys)
    if isinstance(processed, dict):
        for name, meta in processed.items():
            if name not in keys and isinstance(meta, dict) and meta.get("key"):
                keys[name] = meta["key"]
    if not keys:
        keys = {
            "thumbnail": f"processed/{image_id}/thumbnail.png",
            "web": f"processed/{image_id}/web.png",
        }

    variants = {}
    for name, key in keys.items():
        meta = processed.get(name, {}) if isinstance(processed, dict) else {}
        if CLOUDFRONT_DOMAIN:
            url = f"https://{CLOUDFRONT_DOMAIN}/{key}"
            delivery = "cloudfront"
        else:
            url = s3.generate_presigned_url(
                "get_object",
                Params={"Bucket": DEST_BUCKET, "Key": key},
                ExpiresIn=PRESIGN_TTL_SECONDS,
            )
            delivery = "presigned"
        variants[name] = {
            "delivery": delivery,
            "key": key,
            "url": url,
            "contentType": (meta.get("contentType") if isinstance(meta, dict) else None) or "image/png",
            "width": meta.get("width") if isinstance(meta, dict) else None,
            "height": meta.get("height") if isinstance(meta, dict) else None,
            "bytes": meta.get("bytes") if isinstance(meta, dict) else None,
        }

    base.update({"completed": True, "expiresInSeconds": PRESIGN_TTL_SECONDS, "variants": variants})
    return _response(200, base)


def handler(event, context):
    # API Gateway HTTP API (payload format 2.0) proxy event
    http = ((event.get("requestContext") or {}).get("http") or {})
    method = (http.get("method") or event.get("httpMethod") or "GET").upper()
    path = http.get("path") or event.get("path") or "/"
    params = event.get("pathParameters") or {}
    image_id = params.get("id") or params.get("imageId")

    try:
        if method == "OPTIONS":
            return _response(204, {})

        if method == "POST" and path == "/uploads":
            return handle_post_uploads(event)

        if method == "GET" and path == "/health":
            return _response(200, {"ok": True, "service": "imgpipe-api"})

        if method == "GET" and image_id and path.endswith("/variants"):
            return handle_get_variants(image_id)

        if method == "GET" and image_id:
            return handle_get_image(image_id)

        return _response(404, {"error": "Route not found", "method": method, "path": path})
    except Exception as exc:  # keep demo-friendly JSON errors, log full detail
        print(json.dumps({"error": str(exc), "method": method, "path": path}))
        return _response(500, {"error": "Internal server error"})
