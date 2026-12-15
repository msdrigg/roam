#!/usr/bin/env python3
"""List Roam's recent App Store versions and their review state per platform.

    scripts/venv/bin/python scripts/asc_versions.py

Needs APPSTORECONNECT_API_KEY and APPSTORECONNECT_API_ISSUER (in ~/.zshrc). The
key file is ~/.private_keys/AuthKey_<key id>.p8, not ~/.appstoreconnect.
"""

import argparse
import os
import time

import httpx
import jwt

APP_ID = "6469834197"


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--limit", type=int, default=12)
    args = parser.parse_args()

    kid = os.environ["APPSTORECONNECT_API_KEY"]
    issuer = os.environ["APPSTORECONNECT_API_ISSUER"]
    with open(os.path.expanduser(f"~/.private_keys/AuthKey_{kid}.p8")) as f:
        key = f.read()
    now = int(time.time())
    token = jwt.encode(
        {"iss": issuer, "iat": now, "exp": now + 600, "aud": "appstoreconnect-v1"},
        key,
        algorithm="ES256",
        headers={"kid": kid},
    )
    response = httpx.get(
        f"https://api.appstoreconnect.apple.com/v1/apps/{APP_ID}/appStoreVersions",
        params={
            "limit": args.limit,
            "fields[appStoreVersions]": "versionString,platform,appVersionState",
        },
        headers={"Authorization": f"Bearer {token}"},
    )
    response.raise_for_status()
    for version in response.json()["data"]:
        a = version["attributes"]
        print(f"{a['versionString']:7} {a['platform']:10} {a['appVersionState']}")


if __name__ == "__main__":
    main()
