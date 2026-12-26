import base64
import json
import re
import sys
import time
import urllib.parse
from datetime import datetime, timezone

import requests
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import padding

SCOPE = "https://www.googleapis.com/auth/devstorage.read_only"

# Conductly names each backup after the UTC time it was taken.
BACKUP_NAME = re.compile(r"(?:^|/)conductly-(\d{4}-\d{2}-\d{2}_\d{6})\.sql\.gz$")


def backup_time(name: str) -> datetime | None:
    match = BACKUP_NAME.search(name)
    if match is None:
        return None
    try:
        return datetime.strptime(match.group(1), "%Y-%m-%d_%H%M%S").replace(tzinfo=timezone.utc)
    except ValueError:
        return None


def newest_backup(items: list[dict]) -> dict | None:
    """The most recently taken backup.

    Cloud Storage's `updated` time is not used: it also moves when a lifecycle
    rule changes an old backup's storage class.
    """
    dated = [it for it in items if backup_time(it.get("name", "")) is not None]
    return max(dated, key=lambda it: backup_time(it["name"]), default=None)


def newer_loaded(candidate: str, loaded: list[str]) -> str:
    """The newest already loaded backup taken after `candidate`, or an empty string."""
    taken = backup_time(candidate)
    newer = [name for name in loaded if (at := backup_time(name)) is not None and at > taken]
    return max(newer, key=backup_time, default="")


def b64url(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode("ascii")


def mint_token(creds: dict) -> str:
    now = int(time.time())
    header = {"alg": "RS256", "typ": "JWT"}
    claims = {
        "iss": creds["client_email"],
        "scope": SCOPE,
        "aud": creds.get("token_uri", "https://oauth2.googleapis.com/token"),
        "iat": now,
        "exp": now + 3600,
    }
    signing_input = f"{b64url(json.dumps(header).encode())}.{b64url(json.dumps(claims).encode())}"
    key = serialization.load_pem_private_key(creds["private_key"].encode("utf-8"), password=None)
    sig = key.sign(signing_input.encode("ascii"), padding.PKCS1v15(), hashes.SHA256())
    assertion = f"{signing_input}.{b64url(sig)}"

    resp = requests.post(
        claims["aud"],
        data={
            "grant_type": "urn:ietf:params:oauth:grant-type:jwt-bearer",
            "assertion": assertion,
        },
        timeout=20,
    )
    resp.raise_for_status()
    return resp.json()["access_token"]


def list_backups(token: str, bucket: str, prefix: str) -> list[dict]:
    items: list[dict] = []
    page_token = None
    url = "https://storage.googleapis.com/storage/v1/b/" + urllib.parse.quote(bucket, safe="") + "/o"
    while True:
        params = {"prefix": prefix}
        if page_token:
            params["pageToken"] = page_token
        resp = requests.get(
            url,
            headers={"Authorization": f"Bearer {token}"},
            params=params,
            timeout=30,
        )
        resp.raise_for_status()
        data = resp.json()
        for item in data.get("items", []):
            name = item.get("name", "")
            if backup_time(name) is not None:
                items.append(item)
            elif name.endswith(".sql.gz"):
                sys.stderr.write(f"ignoring {name}: no backup time in its name\n")
        page_token = data.get("nextPageToken")
        if not page_token:
            break
    return items


def main() -> int:
    if len(sys.argv) < 5:
        sys.stderr.write(
            "usage: gcs_fetch.py <key.json> <bucket> <prefix> check [loaded object...]\n"
            "       gcs_fetch.py <key.json> <bucket> <prefix> download <dest> <object>\n"
        )
        return 2

    key_path, bucket, prefix, mode = sys.argv[1:5]
    with open(key_path, "r", encoding="utf-8") as fh:
        creds = json.load(fh)

    token = mint_token(creds)
    items = list_backups(token, bucket, prefix)
    if not items:
        sys.stderr.write(f"no backup objects found under gs://{bucket}/{prefix}\n")
        return 1

    if mode == "download":
        if len(sys.argv) < 7:
            sys.stderr.write("download mode requires a destination path and an object name\n")
            return 2
        # Download the backup that was checked, even if a newer one has arrived since.
        chosen = next((it for it in items if it["name"] == sys.argv[6]), None)
        if chosen is None:
            sys.stderr.write(f"gs://{bucket}/{sys.argv[6]} no longer exists\n")
            return 1
    else:
        chosen = newest_backup(items)

    result = {
        "bucket": bucket,
        "object": chosen["name"],
        "size": int(chosen.get("size", 0)),
        "updated": chosen.get("updated", ""),
        "generation": str(chosen.get("generation", "")),
        "taken_epoch": int(backup_time(chosen["name"]).timestamp()),
    }

    if mode == "check":
        result["newer_loaded"] = newer_loaded(chosen["name"], sys.argv[5:])

    if mode == "download":
        dest = sys.argv[5]
        obj_url = (
            "https://storage.googleapis.com/storage/v1/b/"
            + urllib.parse.quote(bucket, safe="")
            + "/o/"
            + urllib.parse.quote(chosen["name"], safe="")
        )
        written = 0
        with requests.get(
            obj_url,
            headers={"Authorization": f"Bearer {token}"},
            params={"alt": "media"},
            stream=True,
            timeout=(20, 300),
        ) as resp:
            resp.raise_for_status()
            with open(dest, "wb") as out:
                for chunk in resp.iter_content(chunk_size=1024 * 1024):
                    if chunk:
                        out.write(chunk)
                        written += len(chunk)
        if result["size"] > 0 and written != result["size"]:
            sys.stderr.write(
                f"incomplete download: expected {result['size']} bytes, got {written}\n"
            )
            return 1
        result["downloaded_bytes"] = written

    print(json.dumps(result))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
