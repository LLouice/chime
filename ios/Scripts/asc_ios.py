#!/usr/bin/env python3
"""App Store Connect helper for Chime iOS (profiles, builds, testers).

Uses the App Store Connect API key from `ASC_KEY_PATH` (default
`~/.config/chime/asc/AuthKey_<ASC_KEY_ID>.p8`), with `ASC_KEY_ID` and `ASC_ISSUER_ID`.
Stdlib + `openssl` only.
"""

from __future__ import annotations

import base64
import json
import os
import plistlib
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

ASC_KEY_DIR = os.path.expanduser(os.environ.get("ASC_KEY_DIR", "~/.config/chime/asc"))
ASC_KEY_ID = os.environ.get("ASC_KEY_ID", "").strip()
ASC_ISSUER_ID = os.environ.get("ASC_ISSUER_ID", "").strip()
BUNDLE_ID = os.environ.get("IOS_BUNDLE_ID", "app.tyrchen.chime")
MACOS_BUNDLE_ID = os.environ.get("MACOS_BUNDLE_ID", "app.tyrchen.inputmethod.Chime")
ICLOUD_CONTAINER = os.environ.get("CHIME_ICLOUD_CONTAINER", "iCloud.app.tyrchen.chime")
MACOS_PROFILE_PATH = os.path.expanduser(
    os.environ.get(
        "MACOS_PROVISION_PROFILE",
        "~/Library/Developer/Xcode/UserData/Provisioning Profiles/Chime-macOS-DeveloperID.provisionprofile",
    )
)
EXTENSION_SUFFIXES = os.environ.get("IOS_EXTENSION_SUFFIXES", "keyboard").split()
API = "https://api.appstoreconnect.apple.com"


def b64url(data: bytes) -> bytes:
    return base64.urlsafe_b64encode(data).rstrip(b"=")


def load_key() -> tuple[str, str, bytes]:
    """Load App Store Connect key ID, issuer ID, and PEM private key from files/env."""
    key_id = ASC_KEY_ID
    issuer = ASC_ISSUER_ID
    key_path = os.path.expanduser(
        os.environ.get("ASC_KEY_PATH", os.path.join(ASC_KEY_DIR, f"AuthKey_{key_id}.p8"))
    )
    if not key_id:
        sys.exit("Set ASC_KEY_ID for the App Store Connect API key.")
    if not issuer:
        sys.exit("Set ASC_ISSUER_ID for the App Store Connect API key.")
    if not os.path.isfile(key_path):
        sys.exit(f"App Store Connect private key not found: {key_path} (set ASC_KEY_PATH).")
    with open(key_path, "rb") as f:
        pem = f.read()
    if b"PRIVATE KEY" not in pem:
        sys.exit(f"App Store Connect private key is not a PEM .p8 file: {key_path}")
    return key_id, issuer, pem


def raw_signature(der: bytes) -> bytes:
    idx = 2 if der[1] < 0x80 else 3
    parts = []
    for _ in range(2):
        length = der[idx + 1]
        parts.append(der[idx + 2 : idx + 2 + length].lstrip(b"\0").rjust(32, b"\0"))
        idx += 2 + length
    return b"".join(parts)


def jwt_token() -> str:
    key_id, issuer, pem = load_key()
    now = int(time.time())
    head = b64url(json.dumps({"alg": "ES256", "kid": key_id, "typ": "JWT"}).encode())
    body = b64url(json.dumps({"iss": issuer, "iat": now, "exp": now + 900, "aud": "appstoreconnect-v1"}).encode())
    signing = head + b"." + body
    rfd, wfd = os.pipe()
    os.write(wfd, pem)
    os.close(wfd)
    der = subprocess.run(
        ["openssl", "dgst", "-sha256", "-sign", f"/dev/fd/{rfd}"],
        input=signing,
        capture_output=True,
        check=True,
        pass_fds=(rfd,),
    ).stdout
    os.close(rfd)
    return (signing + b"." + b64url(raw_signature(der))).decode()


def call(method: str, path: str, body: dict | None = None) -> dict:
    req = urllib.request.Request(
        API + path,
        method=method,
        data=json.dumps(body).encode() if body is not None else None,
        headers={"Authorization": "Bearer " + jwt_token(), "Content-Type": "application/json"},
    )
    try:
        with urllib.request.urlopen(req) as resp:
            raw = resp.read()
    except urllib.error.HTTPError as err:
        sys.exit(f"{method} {path}: {err.code} {err.read().decode()[:800]}")
    return json.loads(raw) if raw else {}


def query(path: str, **params: str) -> str:
    return path + "?" + urllib.parse.urlencode(params, safe="[],")


def ensure_profiles(force_refresh: bool = False) -> None:
    certs = call("GET", query("/v1/certificates", **{"filter[certificateType]": "DISTRIBUTION"}))["data"]
    if not certs:
        sys.exit("No Apple Distribution certificate found on team.")
    wanted = [BUNDLE_ID] + [f"{BUNDLE_ID}.{s}" for s in EXTENSION_SUFFIXES if s]
    bundles = [
        b
        for b in call("GET", query("/v1/bundleIds", **{"filter[identifier]": ",".join(wanted)}))["data"]
        if b["attributes"]["identifier"] in wanted
    ]
    existing_ids = {b["attributes"]["identifier"] for b in bundles}
    for ident in wanted:
        if ident not in existing_ids:
            name = " ".join(ident.replace("-", ".").split("."))
            b = call(
                "POST",
                "/v1/bundleIds",
                {"data": {"type": "bundleIds", "attributes": {"identifier": ident, "name": name, "platform": "IOS"}}},
            )["data"]
            print(f"{ident}: registered App ID ({b['id']})")
            bundles.append(b)

    folders = [
        os.path.expanduser("~/Library/Developer/Xcode/UserData/Provisioning Profiles"),
        os.path.expanduser("~/Library/MobileDevice/Provisioning Profiles"),
    ]
    for folder in folders:
        os.makedirs(folder, exist_ok=True)

    for bundle in bundles:
        ident = bundle["attributes"]["identifier"]
        caps = {
            c["attributes"]["capabilityType"]
            for c in call("GET", f"/v1/bundleIds/{bundle['id']}/bundleIdCapabilities")["data"]
        }
        if "APP_GROUPS" not in caps:
            call(
                "POST",
                "/v1/bundleIdCapabilities",
                {
                    "data": {
                        "type": "bundleIdCapabilities",
                        "attributes": {"capabilityType": "APP_GROUPS"},
                        "relationships": {"bundleId": {"data": {"type": "bundleIds", "id": bundle["id"]}}},
                    }
                },
            )
            print(f"{ident}: enabled APP_GROUPS")

        name = f"{ident} App Store"
        named = call("GET", query("/v1/profiles", **{"filter[name]": name, "filter[profileType]": "IOS_APP_STORE"}))["data"]
        active = [] if force_refresh else [p for p in named if p["attributes"]["profileState"] == "ACTIVE"]
        for stale in named:
            if stale not in active:
                call("DELETE", f"/v1/profiles/{stale['id']}")
        profile = (
            active[0]
            if active
            else call(
                "POST",
                "/v1/profiles",
                {
                    "data": {
                        "type": "profiles",
                        "attributes": {"name": name, "profileType": "IOS_APP_STORE"},
                        "relationships": {
                            "bundleId": {"data": {"type": "bundleIds", "id": bundle["id"]}},
                            "certificates": {"data": [{"type": "certificates", "id": c["id"]} for c in certs]},
                        },
                    }
                },
            )["data"]
        )
        content = base64.b64decode(profile["attributes"]["profileContent"])
        decoded = subprocess.run(
            ["openssl", "cms", "-verify", "-noverify", "-inform", "DER"],
            input=content,
            capture_output=True,
            check=True,
        ).stdout
        uuid = plistlib.loads(decoded)["UUID"]
        for folder in folders:
            with open(os.path.join(folder, f"{uuid}.mobileprovision"), "wb") as f:
                f.write(content)
        print(f"{name}: {uuid} ({'installed' if active else 'created and installed'})")


def ensure_macos_profile(force_refresh: bool = False) -> None:
    certs = call("GET", query("/v1/certificates", **{"filter[certificateType]": "DEVELOPER_ID_APPLICATION"}))["data"]
    if not certs:
        sys.exit("No Developer ID Application certificate found on team.")

    bundles = [
        b
        for b in call("GET", query("/v1/bundleIds", **{"filter[identifier]": MACOS_BUNDLE_ID}))["data"]
        if b["attributes"]["identifier"] == MACOS_BUNDLE_ID
    ]
    if bundles:
        bundle = bundles[0]
    else:
        bundle = call(
            "POST",
            "/v1/bundleIds",
            {
                "data": {
                    "type": "bundleIds",
                    "attributes": {
                        "identifier": MACOS_BUNDLE_ID,
                        "name": "Chime macOS Input Method",
                        "platform": "MAC_OS",
                    },
                }
            },
        )["data"]
        print(f"{MACOS_BUNDLE_ID}: registered macOS App ID ({bundle['id']})")

    caps = {
        c["attributes"]["capabilityType"]
        for c in call("GET", f"/v1/bundleIds/{bundle['id']}/bundleIdCapabilities")["data"]
    }
    if "ICLOUD" not in caps:
        call(
            "POST",
            "/v1/bundleIdCapabilities",
            {
                "data": {
                    "type": "bundleIdCapabilities",
                    "attributes": {
                        "capabilityType": "ICLOUD",
                        "settings": [
                            {
                                "key": "ICLOUD_VERSION",
                                "options": [{"key": "XCODE_6", "enabled": True}],
                            }
                        ],
                    },
                    "relationships": {"bundleId": {"data": {"type": "bundleIds", "id": bundle["id"]}}},
                }
            },
        )
        print(f"{MACOS_BUNDLE_ID}: enabled ICLOUD capability")

    name = f"{MACOS_BUNDLE_ID} Developer ID"
    named = call("GET", query("/v1/profiles", **{"filter[name]": name, "filter[profileType]": "MAC_APP_DIRECT"}))["data"]
    active = [] if force_refresh else [p for p in named if p["attributes"]["profileState"] == "ACTIVE"]
    for stale in named:
        if stale not in active:
            call("DELETE", f"/v1/profiles/{stale['id']}")

    profile = (
        active[0]
        if active
        else call(
            "POST",
            "/v1/profiles",
            {
                "data": {
                    "type": "profiles",
                    "attributes": {"name": name, "profileType": "MAC_APP_DIRECT"},
                    "relationships": {
                        "bundleId": {"data": {"type": "bundleIds", "id": bundle["id"]}},
                        "certificates": {"data": [{"type": "certificates", "id": c["id"]} for c in certs]},
                    },
                }
            },
        )["data"]
    )
    content = base64.b64decode(profile["attributes"]["profileContent"])
    decoded = subprocess.run(
        ["openssl", "cms", "-verify", "-noverify", "-inform", "DER"],
        input=content,
        capture_output=True,
        check=True,
    ).stdout
    pl = plistlib.loads(decoded)
    uuid = pl["UUID"]
    ents = pl.get("Entitlements", {})
    containers = ents.get("com.apple.developer.icloud-container-identifiers") or []

    os.makedirs(os.path.dirname(MACOS_PROFILE_PATH), exist_ok=True)
    with open(MACOS_PROFILE_PATH, "wb") as f:
        f.write(content)
    print(f"{name}: {uuid} -> {MACOS_PROFILE_PATH} ({'installed' if active else 'created and installed'})")
    if ICLOUD_CONTAINER in containers:
        print(f"iCloud container {ICLOUD_CONTAINER}: AUTHORIZED in profile!")
    else:
        print(
            f"NOTE: {ICLOUD_CONTAINER} is NOT yet assigned to {MACOS_BUNDLE_ID} (found: {containers}).\n"
            f"Bind {ICLOUD_CONTAINER} in Apple Developer Portal -> Identifiers -> {MACOS_BUNDLE_ID} -> iCloud -> Configure, "
            f"then re-run `make macos-profile-refresh && make install-macos`."
        )


def list_builds() -> None:
    apps = call("GET", query("/v1/apps", **{"filter[bundleId]": BUNDLE_ID}))["data"]
    if not apps:
        print(f"APP_MISSING: No App Store Connect app record yet for {BUNDLE_ID}.")
        sys.exit(2)
    aid = apps[0]["id"]
    builds = call("GET", query("/v1/builds", **{"filter[app]": aid, "limit": "10", "sort": "-uploadedDate"}))["data"]
    if not builds:
        print(f"App {BUNDLE_ID} (id={aid}) exists, 0 builds uploaded yet.")
        return
    for b in builds:
        a = b["attributes"]
        print(f"{a['version']} | state={a['processingState']} | uploaded={a['uploadedDate']}")


if __name__ == "__main__":
    cmd = sys.argv[1] if len(sys.argv) > 1 else ""
    if cmd == "profiles":
        ensure_profiles(force_refresh=("--refresh" in sys.argv[2:]))
    elif cmd == "macos-profile":
        ensure_macos_profile(force_refresh=("--refresh" in sys.argv[2:]))
    elif cmd == "builds":
        list_builds()
    else:
        sys.exit("Usage: asc_ios.py [profiles [--refresh]|macos-profile [--refresh]|builds]")
