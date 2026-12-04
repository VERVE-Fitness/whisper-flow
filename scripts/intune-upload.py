#!/usr/bin/env python3
"""Upload a new Whisper Flow build to Microsoft Intune.

What it is for
    Puts a new version of the Whisper Flow macOS app into the existing Intune
    "macOS app (DMG)" entry (WhisperFlow, id bd766380-...), so Macs that get the
    app from Intune from now on receive the new build.

When and why
    Written Fri 4 Dec 2026. Niall asked to "upload a new version to flow,
    github and apple business manager intune" in one go. Before this script the
    Intune part was clicks in the Intune portal: build a DMG by hand, open the
    app entry, upload, save.

What it needs
    The Entra app "VERVE Macs (actions)" with the application permission
    DeviceManagementApps.ReadWrite.All. Credentials come from the environment
    (MS_TENANT_ID, MACS_ACTIONS_CLIENT_ID, MACS_ACTIONS_CLIENT_SECRET), or from
    /Users/niallwogan/AIOS/.env if they are not set.

What it does not do
    It does not upgrade Macs that already have Whisper Flow. The Intune entry
    has ignoreVersionDetection on, so Intune treats any installed copy as
    installed. Existing installs update themselves with the app's own Update
    button. Intune content only decides what a Mac that does not yet have the
    app receives.

Safe to repeat
    The app entry keeps serving its previous committed version unless the
    final PATCH (step 12) succeeds. A run that fails part way leaves an unused
    content version behind and changes nothing users see, so just run it again.

Usage
    intune-upload.py --app /path/to/WhisperFlow.app [--app-id <guid>]
                     [--out-dir <dir>] [--dry-run]
    intune-upload.py --self-test
"""

import argparse
import base64
import hashlib
import hmac
import json
import os
import plistlib
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.parse
from pathlib import Path

import requests
from cryptography.hazmat.primitives import padding
from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes

DEFAULT_APP_ID = "bd766380-d461-4bf0-a5f9-277a0e556694"
DEFAULT_OUT_DIR = Path.home() / ".cache" / "whisperflow-build"
ENV_FILE = Path("/Users/niallwogan/AIOS/.env")
ENV_KEYS = ("MS_TENANT_ID", "MACS_ACTIONS_CLIENT_ID", "MACS_ACTIONS_CLIENT_SECRET")
GRAPH = "https://graph.microsoft.com/beta/deviceAppManagement/mobileApps"
DMG_TYPE = "#microsoft.graph.macOSDmgApp"
BLOCK_SIZE = 6 * 1024 * 1024
READ_CHUNK = 1024 * 1024
HTTP_TIMEOUT = 60


class StepFailed(Exception):
    """A Graph or Azure call failed. Carries a message that is safe to print."""


def say(msg):
    print(msg, flush=True)


def refuse(msg):
    say(f"refused: {msg}")
    sys.exit(2)


# ---------------------------------------------------------------- credentials

def parse_env_file(path):
    """Read KEY=VALUE lines. Strips optional matching quotes. No expansion."""
    values = {}
    if not path.exists():
        return values
    for raw in path.read_text().splitlines():
        line = raw.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        if line.startswith("export "):
            line = line[len("export "):]
        key, _, val = line.partition("=")
        val = val.strip()
        if len(val) >= 2 and val[0] == val[-1] and val[0] in ("'", '"'):
            val = val[1:-1]
        values[key.strip()] = val
    return values


def load_credentials():
    creds = {k: os.environ.get(k, "") for k in ENV_KEYS}
    if not all(creds.values()):
        from_file = parse_env_file(ENV_FILE)
        for k in ENV_KEYS:
            if not creds[k]:
                creds[k] = from_file.get(k, "")
    missing = [k for k in ENV_KEYS if not creds[k]]
    if missing:
        say(f"failed: missing credentials {', '.join(missing)} (environment and {ENV_FILE})")
        sys.exit(1)
    return creds


def get_token(creds):
    url = f"https://login.microsoftonline.com/{creds['MS_TENANT_ID']}/oauth2/v2.0/token"
    resp = requests.post(url, data={
        "client_id": creds["MACS_ACTIONS_CLIENT_ID"],
        "client_secret": creds["MACS_ACTIONS_CLIENT_SECRET"],
        "scope": "https://graph.microsoft.com/.default",
        "grant_type": "client_credentials",
    }, timeout=HTTP_TIMEOUT)
    if resp.status_code != 200:
        # The token endpoint error body holds no secret, only an error code and text.
        raise StepFailed(f"token request: HTTP {resp.status_code} {trim(resp.text)}")
    return resp.json()["access_token"]


# ---------------------------------------------------------------- app checks

def read_app_info(app_path):
    with open(app_path / "Contents" / "Info.plist", "rb") as fh:
        info = plistlib.load(fh)
    return {
        "bundle_id": info.get("CFBundleIdentifier", ""),
        "short_version": info.get("CFBundleShortVersionString", ""),
        "build": info.get("CFBundleVersion", ""),
        "min_os": info.get("LSMinimumSystemVersion", ""),
    }


def run_tool(cmd):
    proc = subprocess.run(cmd, capture_output=True, text=True)
    return proc.returncode, (proc.stdout + proc.stderr).strip()


def check_release_build(app_path):
    """Refuse anything that is not a notarised, stapled Developer ID build."""
    code, out = run_tool(["/usr/sbin/spctl", "--assess", "--type", "exec", "-vv", str(app_path)])
    if code != 0 or "Notarized Developer ID" not in out:
        say(f"spctl exit {code}:\n{out}")
        refuse("the app is not accepted by Gatekeeper as a notarised Developer ID build")
    code2, out2 = run_tool(["/usr/bin/xcrun", "stapler", "validate", str(app_path)])
    if code2 != 0:
        say(f"stapler exit {code2}:\n{out2}")
        refuse("the notarisation ticket is not stapled to the app")
    say("checked: Gatekeeper accepts it as Notarized Developer ID and the ticket is stapled")


# ---------------------------------------------------------------- DMG + crypto

def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(READ_CHUNK), b""):
            h.update(chunk)
    return h.digest()


def build_dmg(app_path, out_dir, short_version):
    out_dir.mkdir(parents=True, exist_ok=True)
    dmg = out_dir / f"WhisperFlow-{short_version}.dmg"
    staging = Path(tempfile.mkdtemp(prefix="wf-dmg-staging-"))
    try:
        subprocess.run(["/usr/bin/ditto", str(app_path), str(staging / app_path.name)], check=True)
        subprocess.run(["/usr/bin/hdiutil", "create", "-quiet", "-volname", "Whisper Flow",
                        "-srcfolder", str(staging), "-format", "UDZO", "-ov", str(dmg)], check=True)
    finally:
        shutil.rmtree(staging, ignore_errors=True)
    return dmg


def encrypt_file(src, dst):
    """Encrypt src into the Intune layout: HMAC(32) + IV(16) + AES-256-CBC ciphertext.

    The HMAC is HMAC-SHA256 with its own key over IV + ciphertext. Returns the
    fileEncryptionInfo dict Graph wants at commit time.
    """
    aes_key = os.urandom(32)
    mac_key = os.urandom(32)
    iv = os.urandom(16)
    encryptor = Cipher(algorithms.AES(aes_key), modes.CBC(iv)).encryptor()
    padder = padding.PKCS7(128).padder()
    mac = hmac.new(mac_key, iv, hashlib.sha256)
    digest = hashlib.sha256()

    with open(src, "rb") as fin, open(dst, "wb") as fout:
        fout.write(b"\0" * 32)  # placeholder for the HMAC, filled in at the end
        fout.write(iv)
        for chunk in iter(lambda: fin.read(READ_CHUNK), b""):
            digest.update(chunk)
            ct = encryptor.update(padder.update(chunk))
            mac.update(ct)
            fout.write(ct)
        ct = encryptor.update(padder.finalize()) + encryptor.finalize()
        mac.update(ct)
        fout.write(ct)
        tag = mac.digest()
        fout.seek(0)
        fout.write(tag)

    b64 = lambda b: base64.b64encode(b).decode()
    return {
        "encryptionKey": b64(aes_key),
        "macKey": b64(mac_key),
        "initializationVector": b64(iv),
        "mac": b64(tag),
        "profileIdentifier": "ProfileVersion1",
        "fileDigest": b64(digest.digest()),
        "fileDigestAlgorithm": "SHA256",
    }


def decrypt_file(path, info):
    """Reverse of encrypt_file, for the self-test. Checks the HMAC first."""
    data = Path(path).read_bytes()
    tag, iv, ct = data[:32], data[32:48], data[48:]
    mac_key = base64.b64decode(info["macKey"])
    expected = hmac.new(mac_key, iv + ct, hashlib.sha256).digest()
    assert hmac.compare_digest(tag, expected), "HMAC mismatch"
    assert tag == base64.b64decode(info["mac"]), "stored mac differs from file"
    assert iv == base64.b64decode(info["initializationVector"]), "IV differs"
    dec = Cipher(algorithms.AES(base64.b64decode(info["encryptionKey"])), modes.CBC(iv)).decryptor()
    padded = dec.update(ct) + dec.finalize()
    unpadder = padding.PKCS7(128).unpadder()
    return unpadder.update(padded) + unpadder.finalize()


def self_test():
    with tempfile.TemporaryDirectory(prefix="wf-intune-selftest-") as tmp:
        for size in (0, 1, 15, 16, 17, 1000, READ_CHUNK + 5):
            src = Path(tmp) / f"plain-{size}"
            dst = Path(tmp) / f"plain-{size}.bin"
            plain = os.urandom(size)
            src.write_bytes(plain)
            info = encrypt_file(src, dst)
            padded_len = (size // 16 + 1) * 16
            assert dst.stat().st_size == 48 + padded_len, f"size wrong for {size}"
            assert decrypt_file(dst, info) == plain, f"plaintext differs for {size}"
            assert base64.b64decode(info["fileDigest"]) == hashlib.sha256(plain).digest()
            assert sha256_file(src) == hashlib.sha256(plain).digest()
    say("self-test ok")


# ---------------------------------------------------------------- Graph helpers

def trim(text, limit=400):
    text = (text or "").replace("\n", " ")
    return text[:limit]


class Graph:
    def __init__(self, token):
        self.s = requests.Session()
        self.s.headers.update({"Authorization": f"Bearer {token}"})

    def call(self, step, method, url, body=None, ok=(200,)):
        try:
            resp = self.s.request(method, url, json=body, timeout=HTTP_TIMEOUT)
        except requests.RequestException as exc:
            raise StepFailed(f"{step}: network error {type(exc).__name__}")
        if resp.status_code not in ok:
            raise StepFailed(f"{step}: HTTP {resp.status_code} {trim(resp.text)}")
        return resp.json() if resp.content else {}


def poll_file(graph, url, step, want, timeout_s):
    deadline = time.monotonic() + timeout_s
    while True:
        f = graph.call(step, "GET", url)
        state = f.get("uploadState", "")
        if state == want:
            return f
        if "failed" in state.lower():
            raise StepFailed(f"{step}: uploadState {state}")
        if time.monotonic() > deadline:
            raise StepFailed(f"{step}: timed out after {timeout_s}s, uploadState {state}")
        time.sleep(3)


# ---------------------------------------------------------------- Azure upload

def put_with_retry(session, url, data, headers, step):
    """PUT to the SAS URL. Error text never includes the URL."""
    last = ""
    for attempt in range(1, 5):
        try:
            resp = session.put(url, data=data, headers=headers, timeout=120)
            if resp.status_code == 201:
                return
            last = f"HTTP {resp.status_code} {trim(resp.text)}"
        except requests.RequestException as exc:
            last = f"network error {type(exc).__name__}"
        if attempt < 4:
            time.sleep(2 ** attempt)
    raise StepFailed(f"{step}: {last}")


def upload_blob(sas_uri, bin_path):
    # The SAS URI Intune hands out lasts several minutes. A ~30 MB file uploads
    # well inside that, so this does not renew it (renewUpload) mid-upload.
    session = requests.Session()
    size = bin_path.stat().st_size
    n = max(1, -(-size // BLOCK_SIZE))
    ids = []
    with open(bin_path, "rb") as fh:
        for i in range(n):
            chunk = fh.read(BLOCK_SIZE)
            block_id = base64.b64encode(f"{i:04d}".encode()).decode()
            ids.append(block_id)
            url = f"{sas_uri}&comp=block&blockid={urllib.parse.quote(block_id, safe='')}"
            put_with_retry(session, url, chunk, {"x-ms-blob-type": "BlockBlob"},
                           f"step 10 (upload block {i + 1})")
            say(f"uploaded block {i + 1} of {n}")
    xml = ('<?xml version="1.0" encoding="utf-8"?><BlockList>'
           + "".join(f"<Latest>{b}</Latest>" for b in ids) + "</BlockList>")
    put_with_retry(session, f"{sas_uri}&comp=blocklist", xml.encode(),
                   {"Content-Type": "text/xml"}, "step 10 (block list)")
    say(f"uploaded block list ({n} blocks)")


# ---------------------------------------------------------------- main flow

def upload(graph, base, dmg, bin_path, enc_info, app, plain_size, enc_size):
    cv = graph.call("step 7 (create content version)", "POST",
                    f"{base}/microsoft.graph.macOSDmgApp/contentVersions", {}, ok=(200, 201))
    v = cv["id"]
    say(f"created content version {v}")
    files_url = f"{base}/microsoft.graph.macOSDmgApp/contentVersions/{v}/files"

    f = graph.call("step 8 (create content file)", "POST", files_url, {
        "@odata.type": "#microsoft.graph.mobileAppContentFile",
        "name": dmg.name,
        "size": plain_size,
        "sizeEncrypted": enc_size,
        "manifest": None,
        "isDependency": False,
    }, ok=(200, 201))
    file_url = f"{files_url}/{f['id']}"
    say(f"created content file {f['id']}")

    f = poll_file(graph, file_url, "step 9 (wait for upload URL)", "azureStorageUriRequestSuccess", 180)
    sas = f.get("azureStorageUri") or ""
    if not sas:
        raise StepFailed("step 9 (wait for upload URL): no azureStorageUri in response")
    say("got upload URL from Intune")

    upload_blob(sas, bin_path)

    graph.call("step 11 (commit file)", "POST", f"{file_url}/commit",
               {"fileEncryptionInfo": enc_info}, ok=(200, 204))
    poll_file(graph, file_url, "step 11 (wait for commit)", "commitFileSuccess", 300)
    say("Intune committed the file")

    graph.call("step 12 (point app at new content)", "PATCH", base, {
        "@odata.type": DMG_TYPE,
        "committedContentVersion": v,
        "fileName": dmg.name,
        "primaryBundleVersion": app["short_version"],
        "includedApps": [{
            "@odata.type": "#microsoft.graph.macOSIncludedApp",
            "bundleId": app["bundle_id"],
            "bundleVersion": app["short_version"],
        }],
    }, ok=(200, 204))
    say(f"app entry now points at content version {v}")
    return v


def main():
    ap = argparse.ArgumentParser(description="Upload a Whisper Flow build to Intune.")
    ap.add_argument("--app", type=Path, help="path to WhisperFlow.app")
    ap.add_argument("--app-id", default=DEFAULT_APP_ID)
    ap.add_argument("--out-dir", type=Path, default=DEFAULT_OUT_DIR)
    ap.add_argument("--dry-run", action="store_true", help="build and encrypt, send nothing")
    ap.add_argument("--self-test", action="store_true", help="test the encryption offline")
    args = ap.parse_args()

    if args.self_test:
        self_test()
        return 0
    if not args.app:
        ap.error("--app is required")

    app_path = args.app.expanduser().resolve()
    if app_path.suffix != ".app" or not app_path.is_dir():
        refuse(f"{app_path} is not a .app bundle")

    # Step 1
    app = read_app_info(app_path)
    say(f"read app: {app['bundle_id']} version {app['short_version']} "
        f"build {app['build']} minimum macOS {app['min_os']}")

    # Step 2
    check_release_build(app_path)

    # Step 3
    creds = load_credentials()
    base = f"{GRAPH}/{args.app_id}"
    try:
        graph = Graph(get_token(creds))
        current = graph.call("step 3 (read app entry)", "GET", base)
    except StepFailed as exc:
        say(f"failed at {exc}")
        return 1
    del creds
    say(f"Intune app: {current.get('displayName')} version {current.get('primaryBundleVersion')} "
        f"committed content version {current.get('committedContentVersion')}")
    if current.get("@odata.type") != DMG_TYPE:
        refuse(f"app entry is {current.get('@odata.type')}, expected {DMG_TYPE}")
    if app["bundle_id"] != current.get("primaryBundleId"):
        refuse(f"bundle id {app['bundle_id']} does not match the entry's {current.get('primaryBundleId')}")

    # Step 4
    out_dir = args.out_dir.expanduser().resolve()
    dmg = build_dmg(app_path, out_dir, app["short_version"])
    plain_size = dmg.stat().st_size
    say(f"built {dmg} ({plain_size} bytes, sha256 {sha256_file(dmg).hex()})")

    # Step 5
    bin_path = dmg.with_name(dmg.name + ".bin")
    enc_info = encrypt_file(dmg, bin_path)
    enc_size = bin_path.stat().st_size
    say(f"encrypted: plain {plain_size} bytes, encrypted {enc_size} bytes")

    # Step 6
    if args.dry_run:
        bin_path.unlink(missing_ok=True)
        say("dry run: nothing was sent to Intune")
        return 0

    # Steps 7 to 12
    try:
        new_v = upload(graph, base, dmg, bin_path, enc_info, app, plain_size, enc_size)
        # Step 13
        after = graph.call("step 13 (read app entry back)", "GET", base)
    except StepFailed as exc:
        say(f"failed at {exc}")
        say("the app entry still serves its previous committed version unless step 12 succeeded; safe to run again")
        return 1
    finally:
        bin_path.unlink(missing_ok=True)

    say(f"Intune now: committed content version {after.get('committedContentVersion')}, "
        f"version {after.get('primaryBundleVersion')}, file {after.get('fileName')}, size {after.get('size')}")
    if str(after.get("committedContentVersion")) != str(new_v):
        say(f"failed: committed content version is {after.get('committedContentVersion')}, expected {new_v}")
        return 1
    say(f"done: kept {dmg}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
