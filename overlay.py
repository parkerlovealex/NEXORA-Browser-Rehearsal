#!/usr/bin/env python3
"""Stage 6E rehearsal config overlay + isolation assertions.

Two modes:

  overlay.py --app <checkout> --version <x.y.z>
      1. Isolation assertions BEFORE touching anything: the checked-out
         app must be the production configuration exactly (production
         updater endpoint, production public key by SHA-256 of its
         base64 string as stored in tauri.conf.json,
         requireSignedVersion true, installMode passive,
         createUpdaterArtifacts true, and one consistent version
         across tauri.conf.json / package.json / Cargo.toml).
         Any drift fails the build: a rehearsal must never silently
         start from something that is not production.
      2. Overlay exactly three things: the version (all three files),
         the updater endpoint (rehearsal repo), and the updater public
         key (rehearsal key). Nothing else changes; productName and
         identifier stay production's, so the rehearsal install lands
         in the same install dir / app-data dir a real update would.
      3. Assertions AFTER: versions equal the target everywhere, the
         endpoint and key are exactly the rehearsal ones, and no
         production endpoint or production key string remains anywhere
         in tauri.conf.json.

  overlay.py --check-sig <file.sig> --version <x.y.z>
      Decode a Tauri updater .sig (base64 of the minisign signature
      text) and assert its trusted comment carries an authenticated
      `version:` field equal to the target. The app is built with
      requireSignedVersion: true, so a package whose signature has no
      signed version would be refused by the app itself
      (missing-signed-version, Stage 6B Phase F). Failing here, at
      build time, is the honest place: publishing such an R2 would
      only produce a confusing rig failure later. CLI >= 2.11.5
      records the signed version automatically; the locked CLI is
      2.13.0.

The rehearsal public key below is public by design (it is embedded in
every rehearsal build). No secret value appears in this file.
"""

import argparse
import base64
import hashlib
import json
import re
import sys
from pathlib import Path

PROD_ENDPOINT = (
    "https://github.com/parkerlovealex/NEXORA-Browser"
    "/releases/latest/download/latest.json"
)
# SHA-256 of the production pubkey base64 string exactly as stored in
# src-tauri/tauri.conf.json (key ID 5FE88664ED7D8DCF).
PROD_PUBKEY_SHA256 = (
    "d25e34421bca307b8cc2d5669c9416dbb9f79d109f98aab2c098ef7953a16660"
)
REHEARSAL_ENDPOINT = (
    "https://github.com/parkerlovealex/NEXORA-Browser-Rehearsal"
    "/releases/latest/download/latest.json"
)
# nexora-rehearsal.key.pub, verbatim (public key, safe to embed).
REHEARSAL_PUBKEY = (
    "dW50cnVzdGVkIGNvbW1lbnQ6IG1pbmlzaWduIHB1YmxpYyBrZXk6IDczQ0VBRTE3OTlGMTBCQTgK"
    "UldTb0MvR1pGNjdPYzkwUHIxUlM2N0FSZXg1VlkwTzY5b0ZmKzZQQk9JS0hDTGtyUzdCaGcyQjIK"
)
REHEARSAL_PUBKEY_SHA256 = hashlib.sha256(REHEARSAL_PUBKEY.encode()).hexdigest()

SEMVER = re.compile(r"^\d+\.\d+\.\d+$")


def fail(msg: str) -> "SystemExit":
    print(f"::error::overlay: {msg}", file=sys.stderr)
    return SystemExit(1)


def sha256_text(s: str) -> str:
    return hashlib.sha256(s.encode()).hexdigest()


def cargo_package_version(text: str) -> str:
    """The version in Cargo.toml's [package] section, nothing else."""
    section = None
    for line in text.splitlines():
        stripped = line.strip()
        if stripped.startswith("[") and stripped.endswith("]"):
            section = stripped
            continue
        if section == "[package]":
            m = re.match(r'version\s*=\s*"([^"]+)"', stripped)
            if m:
                return m.group(1)
    raise fail("Cargo.toml: no version found in [package]")


def set_cargo_package_version(text: str, version: str) -> str:
    section = None
    out = []
    done = False
    for line in text.splitlines(keepends=True):
        stripped = line.strip()
        if stripped.startswith("[") and stripped.endswith("]"):
            section = stripped
        if not done and section == "[package]":
            new, n = re.subn(
                r'^(version\s*=\s*")[^"]+(")',
                rf"\g<1>{version}\g<2>",
                line,
                count=1,
            )
            if n:
                line, done = new, True
        out.append(line)
    if not done:
        raise fail("Cargo.toml: could not rewrite [package] version")
    return "".join(out)


def overlay(app: Path, version: str) -> None:
    if not SEMVER.match(version):
        raise fail(f"target version is not x.y.z: {version!r}")
    conf_path = app / "src-tauri" / "tauri.conf.json"
    pkg_path = app / "package.json"
    cargo_path = app / "src-tauri" / "Cargo.toml"
    for p in (conf_path, pkg_path, cargo_path):
        if not p.is_file():
            raise fail(f"missing file in app checkout: {p}")

    conf = json.loads(conf_path.read_text(encoding="utf-8"))
    pkg = json.loads(pkg_path.read_text(encoding="utf-8"))
    cargo_text = cargo_path.read_text(encoding="utf-8")

    # ---- isolation assertions BEFORE overlay (production exactly) ----
    updater = conf.get("plugins", {}).get("updater", {})
    endpoints = updater.get("endpoints")
    if endpoints != [PROD_ENDPOINT]:
        raise fail(f"pre-overlay endpoints are not production exactly: {endpoints!r}")
    pubkey = updater.get("pubkey", "")
    if sha256_text(pubkey) != PROD_PUBKEY_SHA256:
        raise fail(
            "pre-overlay pubkey SHA-256 is not the production key: "
            f"{sha256_text(pubkey)}"
        )
    if updater.get("requireSignedVersion") is not True:
        raise fail("pre-overlay requireSignedVersion is not true")
    if updater.get("windows", {}).get("installMode") != "passive":
        raise fail("pre-overlay windows.installMode is not 'passive'")
    if conf.get("bundle", {}).get("createUpdaterArtifacts") is not True:
        raise fail("pre-overlay bundle.createUpdaterArtifacts is not true")
    base_versions = {
        "tauri.conf.json": conf.get("version"),
        "package.json": pkg.get("version"),
        "Cargo.toml": cargo_package_version(cargo_text),
    }
    if len(set(base_versions.values())) != 1:
        raise fail(f"pre-overlay versions disagree: {base_versions}")
    base_version = conf["version"]
    product_name, identifier = conf.get("productName"), conf.get("identifier")
    print(f"overlay: isolation OK (production config, base version {base_version})")
    print(f"overlay: production pubkey sha256 {PROD_PUBKEY_SHA256} confirmed")

    # ---- overlay: version + endpoint + pubkey, nothing else ----
    conf["version"] = version
    updater["endpoints"] = [REHEARSAL_ENDPOINT]
    updater["pubkey"] = REHEARSAL_PUBKEY
    conf_path.write_text(json.dumps(conf, indent=2) + "\n", encoding="utf-8")
    pkg["version"] = version
    pkg_path.write_text(json.dumps(pkg, indent=2) + "\n", encoding="utf-8")
    cargo_path.write_text(
        set_cargo_package_version(cargo_text, version), encoding="utf-8"
    )

    # ---- assertions AFTER overlay ----
    conf2 = json.loads(conf_path.read_text(encoding="utf-8"))
    pkg2 = json.loads(pkg_path.read_text(encoding="utf-8"))
    cargo2 = cargo_path.read_text(encoding="utf-8")
    updater2 = conf2["plugins"]["updater"]
    after_versions = {
        "tauri.conf.json": conf2.get("version"),
        "package.json": pkg2.get("version"),
        "Cargo.toml": cargo_package_version(cargo2),
    }
    if set(after_versions.values()) != {version}:
        raise fail(f"post-overlay versions are not all {version}: {after_versions}")
    if updater2.get("endpoints") != [REHEARSAL_ENDPOINT]:
        raise fail(f"post-overlay endpoints wrong: {updater2.get('endpoints')!r}")
    if updater2.get("pubkey") != REHEARSAL_PUBKEY:
        raise fail("post-overlay pubkey is not the rehearsal key exactly")
    if sha256_text(updater2["pubkey"]) != REHEARSAL_PUBKEY_SHA256:
        raise fail("post-overlay pubkey SHA-256 mismatch")
    conf_text = conf_path.read_text(encoding="utf-8")
    if PROD_ENDPOINT in conf_text or "parkerlovealex/NEXORA-Browser/" in conf_text:
        raise fail("production endpoint still present in tauri.conf.json")
    if sha256_text(pubkey) == REHEARSAL_PUBKEY_SHA256:
        raise fail("rehearsal key equals production key (impossible state)")
    if pubkey in conf_text:
        raise fail("production pubkey still present in tauri.conf.json")
    if updater2.get("requireSignedVersion") is not True:
        raise fail("post-overlay requireSignedVersion changed")
    if updater2.get("windows", {}).get("installMode") != "passive":
        raise fail("post-overlay installMode changed")
    if conf2.get("bundle", {}).get("createUpdaterArtifacts") is not True:
        raise fail("post-overlay createUpdaterArtifacts changed")
    if conf2.get("productName") != product_name or conf2.get("identifier") != identifier:
        raise fail("post-overlay productName/identifier changed (must stay production's)")
    print(f"overlay: version {base_version} -> {version} in tauri.conf.json, package.json, Cargo.toml")
    print(f"overlay: endpoint -> {REHEARSAL_ENDPOINT}")
    print(f"overlay: pubkey -> rehearsal key (sha256 {REHEARSAL_PUBKEY_SHA256})")
    print("overlay: POST-OVERLAY ASSERTIONS PASS")


def check_sig(sig_path: Path, version: str) -> None:
    raw = sig_path.read_text(encoding="utf-8").strip()
    text = raw
    if "trusted comment" not in text:
        try:
            text = base64.b64decode(raw, validate=True).decode("utf-8", "replace")
        except Exception:
            raise fail(f"{sig_path}: signature is neither minisign text nor base64 of it")
    trusted = [ln for ln in text.splitlines() if ln.startswith("trusted comment:")]
    if not trusted:
        raise fail(f"{sig_path}: no trusted comment line in signature")
    print(f"check-sig: {trusted[0]}")
    m = re.search(r"\bversion:\s*([0-9]+\.[0-9]+\.[0-9]+)\b", trusted[0])
    if not m:
        raise fail(
            f"{sig_path}: trusted comment carries no signed version; "
            "the app (requireSignedVersion) would refuse this package "
            "as missing-signed-version. Was it signed by CLI >= 2.11.5?"
        )
    if m.group(1) != version:
        raise fail(f"{sig_path}: signed version {m.group(1)} != target {version}")
    print(f"check-sig: signed version {m.group(1)} confirmed for {sig_path.name}")


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--app", type=Path, help="app checkout root (overlay mode)")
    ap.add_argument("--check-sig", type=Path, help=".sig file to verify (check mode)")
    ap.add_argument("--version", required=True, help="target version x.y.z")
    args = ap.parse_args()
    if bool(args.app) == bool(args.check_sig):
        ap.error("give exactly one of --app or --check-sig")
    if args.app:
        overlay(args.app, args.version)
    else:
        check_sig(args.check_sig, args.version)


if __name__ == "__main__":
    main()
