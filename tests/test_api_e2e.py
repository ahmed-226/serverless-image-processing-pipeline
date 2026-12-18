import json
import sys
import time
import urllib.error
import urllib.request

BASE = sys.argv[1] if len(sys.argv) > 1 else ""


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
        with urllib.request.urlopen(r, timeout=60) as resp:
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


print("BASE:", BASE)

status, health = req_json("GET", f"{BASE}/health")
print("GET /health ->", status, health)
assert status == 200 and health.get("ok") is True

status, bad = req_json("POST", f"{BASE}/uploads", {"filename": "x.txt", "contentType": "text/plain"})
print("POST /uploads invalid ->", status, bad)
assert status == 400, bad

status, missing = req_json("GET", f"{BASE}/images/does-not-exist-123")
print("GET missing ->", status, missing)
assert status == 404, missing

status, created = req_json("POST", f"{BASE}/uploads", {"filename": "api-test.jpg", "contentType": "image/jpeg"})
print("POST /uploads ->", status, {k: created[k] for k in created if k != "uploadUrl"})
assert status == 200, created
image_id = created["imageId"]
upload_url = created["uploadUrl"]
assert created["status"] == "PENDING"

# fetch a real JPEG
jpg_url = "https://picsum.photos/800/500.jpg"
with urllib.request.urlopen(jpg_url, timeout=60) as resp:
    jpg = resp.read()
print("downloaded jpg bytes:", len(jpg), jpg[:3])
assert jpg[:2] == b"\xff\xd8"

status, body = req("PUT", upload_url, data=jpg, headers={"Content-Type": "image/jpeg"})
print("PUT presigned ->", status)
assert status in (200, 204), (status, body[:500])

status, img = req_json("GET", f"{BASE}/images/{image_id}")
print("GET /images/{id} immediate ->", status, img.get("status"))

deadline = time.time() + 180
variants = {}
st = None
while time.time() < deadline:
    status, v = req_json("GET", f"{BASE}/images/{image_id}/variants")
    st = v.get("status")
    print("poll variants ->", status, st)
    if st == "COMPLETED":
        variants = v.get("variants") or {}
        break
    if st == "FAILED":
        print("FAILED payload:", v)
        break
    time.sleep(5)

assert st == "COMPLETED", f"not completed, last={st} variants={variants}"
assert "thumbnail" in variants and "web" in variants, variants

for name in ("thumbnail", "web"):
    url = variants[name]["url"]
    with urllib.request.urlopen(url, timeout=60) as resp:
        data = resp.read()
    print(name, "bytes:", len(data), "png:", data[:4] == b"\x89PNG", "key:", variants[name]["key"])
    assert data[:4] == b"\x89PNG", name
    assert len(data) > 0

assert variants["thumbnail"]["key"].startswith(f"processed/{image_id}/")
print("E2E_OK imageId=", image_id)
print(json.dumps({"imageId": image_id, "variants": {k: v["key"] for k, v in variants.items()}}, indent=2))
