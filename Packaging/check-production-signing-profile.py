#!/usr/bin/env python3
"""Read the shared signing record for a status-only production profile check."""
import base64
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
from urllib.parse import urlencode, urlsplit


BAO_ADDR_ENV = "BAO_ADDR"
BAO_ADDR_PATTERN = re.compile(r"https://[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+")
BAO_ROLE = "brewmdm-macos-agent"
KV_PATH = "brewmdm/macos-agent"
PROFILE_KEY = "BREWMDM_PRODUCTION_DAEMON_PROVISIONING_PROFILE_BASE64"
LEGACY_RESPONSE = "/tmp/bao-kv.json"
OIDC_URL = "ACTIONS_ID_TOKEN_REQUEST_URL"
OIDC_TOKEN = "ACTIONS_ID_TOKEN_REQUEST_TOKEN"
WORKFLOW = Path(".github/workflows/release-package.yml")
SIGNER = Path("Packaging/sign-daemon-bundle.sh")


def quiet(call, *args):
    # Errors from auth, decoding and tools may embed data. Only the caller's
    # fixed check result can leave this exception boundary.
    try:
        return call(*args)
    except Exception:
        return None


def capture(command, data):
    return subprocess.run(
        command, input=data, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
        check=True, timeout=20,
        env={key: value for key, value in os.environ.items()
             if key not in (BAO_ADDR_ENV, OIDC_URL, OIDC_TOKEN, "SSLKEYLOGFILE", "QLOGDIR")},
    ).stdout


def request(url, header, payload=None):
    options = [("url", url), ("header", header)]
    if payload is not None:
        options += [("data-raw", json.dumps(payload))]
    # Printable ASCII lets JSON quote backslash and double quote exactly as
    # curl's config grammar does, without permitting a second config line.
    if any(not value.isascii() or not value.isprintable() for _, value in options):
        raise ValueError()
    config = "".join(f"{name} = {json.dumps(value)}\n" for name, value in options).encode("ascii")
    # Use the runner's curl, DNS and TLS verification as usual. Do not load
    # curlrc, enable redirects or let curl choose a file to write. Both the
    # request config and response cross private pipes, never argv or a file.
    output = capture((
        "curl", "--disable", "--silent", "--globoff", "--proto", "=https",
        "--connect-timeout", "5", "--max-time", "15", "--max-filesize", "4194304",
        "--write-out", "\n%{http_code}", "--config", "-",
    ), config)
    body, separator, status = output.rpartition(b"\n")
    if not separator or status != b"200":
        raise ValueError()
    return json.loads(body)


def credential(value):
    if not isinstance(value, str) or not value or not value.isascii():
        raise ValueError()
    if not value.isprintable() or " " in value:
        raise ValueError()
    return value


def vault_address():
    address = os.environ.pop(BAO_ADDR_ENV, "")
    if not BAO_ADDR_PATTERN.fullmatch(address):
        raise ValueError()
    return address


def read_profile():
    bao_addr = vault_address()
    oidc_url = os.environ.pop(OIDC_URL)
    oidc_token = credential(os.environ.pop(OIDC_TOKEN))
    oidc = urlsplit(oidc_url)
    if oidc.scheme != "https" or not oidc.hostname or oidc.username is not None or oidc.fragment:
        raise ValueError()
    audience = urlencode({"audience": bao_addr})
    separator = "&" if oidc.query else "?"
    issued = request(f"{oidc_url}{separator}{audience}", f"Authorization: bearer {oidc_token}")
    jwt = credential(issued["value"])
    login = request(
        f"{bao_addr}/v1/auth/gha/login", "Content-Type: application/json", {"role": BAO_ROLE, "jwt": jwt},
    )
    bao_token = credential(login["auth"]["client_token"])
    record = request(f"{bao_addr}/v1/secret/data/{KV_PATH}", f"X-Vault-Token: {bao_token}")["data"]["data"]
    # Match the pinned action's key spelling, but do not export any record
    # fields. Ambiguous spellings and non-string profiles fail closed.
    profile, = (value for name, value in record.items() if name.upper().replace("-", "_") == PROFILE_KEY)
    if not isinstance(profile, str):
        raise TypeError()
    return base64.b64decode(b"".join(profile.encode("ascii").split()), validate=True)


def literal_pin(path, prefix, expression):
    value, = (
        line[len(prefix):] for line in path.read_text(encoding="utf-8").splitlines()
        if line.startswith(prefix)
    )
    match = re.fullmatch(expression, value)
    if match is None:
        raise ValueError()
    return match[1]


def identity_matches():
    configured = literal_pin(WORKFLOW, "      BREWMDM_APPLICATION_SIGNING_IDENTITY: ", r"([0-9A-F]{40})")
    expected = literal_pin(SIGNER, "expected_identity=", r"'([0-9A-F]{40})'")
    return configured == expected


def certificate_matches(der):
    expected = literal_pin(SIGNER, "expected_certificate_sha256=", r"'([0-9A-F]{64})'")
    fingerprint = capture(("/usr/bin/openssl", "x509", "-inform", "der", "-noout", "-fingerprint", "-sha256"), der)
    _, _, digest = fingerprint.rstrip(b"\n").partition(b"=")
    return digest.replace(b":", b"") == expected.encode("ascii")


def check_profile(profile, checks):
    # As in the signer, decode CMS without importing certificates or looking
    # at a keychain. The signer also guards this production application prefix.
    decoded = quiet(capture, ("/usr/bin/openssl", "smime", "-inform", "der", "-verify", "-noverify"), profile)
    if decoded is None:
        return
    checks["profile decode"] = True
    plist = quiet(plistlib.loads, decoded)
    if not isinstance(plist, dict):
        return
    team = quiet(literal_pin, SIGNER, "expected_team_identifier=", r"'([0-9A-Z]{10})'")
    entitlements = plist.get("Entitlements")
    if team is not None and isinstance(entitlements, dict):
        checks["application"] = entitlements.get("com.apple.application-identifier") == f"{team}.app.brewmdm.daemon"
        checks["team and access group"] = (
            entitlements.get("com.apple.developer.team-identifier") == team
            and entitlements.get("keychain-access-groups") == [f"{team}.*"]
        )
    certificates = plist.get("DeveloperCertificates")
    if isinstance(certificates, list) and certificates and isinstance(certificates[0], bytes):
        checks["public certificate"] = quiet(certificate_matches, certificates[0]) is True


def response_absent():
    # A dangling symlink, unreadable path or pre-existing file is not clear.
    # Test presence only; never open, follow or remove it.
    try:
        os.lstat(LEGACY_RESPONSE)
    except FileNotFoundError:
        return True
    except OSError:
        pass
    return False


def main():
    checks = dict.fromkeys((
        "configured public identity", "profile decode", "application",
        "team and access group", "public certificate",
    ), False)
    absent_before = response_absent()
    try:
        if absent_before:
            checks["configured public identity"] = quiet(identity_matches) is True
            profile = quiet(read_profile)
            if profile is not None:
                check_profile(profile, checks)
    finally:
        absent_after = response_absent()
        for name, passed in checks.items():
            print(f"{name}: {'pass' if passed else 'fail'}")
        if absent_before and absent_after:
            print("response file guard: pass")
        else:
            print(f"response file guard: fail {LEGACY_RESPONSE}")
    return 0 if all(checks.values()) and absent_before and absent_after else 1


if __name__ == "__main__":
    raise SystemExit(main())
