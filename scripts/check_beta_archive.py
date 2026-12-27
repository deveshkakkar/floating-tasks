"""Validate a local release archive without uploading it or printing deployment settings."""
import argparse
from pathlib import Path
import plistlib
from urllib.parse import urlparse


def check(root):
    apps = list((root / "Products/Applications").glob("*.app"))
    if len(apps) != 1:
        raise ValueError("Expected one archived app")
    app = apps[0]
    bundles = [app, *sorted((app / "PlugIns").glob("*.appex"))]
    if len(bundles) != 3:
        raise ValueError("Expected app, share extension and widget")
    versions = set()
    ids = set()
    for bundle in bundles:
        info = plistlib.loads((bundle / "Info.plist").read_bytes())
        identifier = info["CFBundleIdentifier"]
        ids.add(identifier)
        versions.add((info["CFBundleShortVersionString"], info["CFBundleVersion"]))
        if bundle == app:
            base = identifier
            for key in ["COGNITO_AUTHORIZATION_ENDPOINT", "COGNITO_TOKEN_ENDPOINT"]:
                if not urlparse(info.get(key, "")).hostname or urlparse(info[key]).scheme != "https":
                    raise ValueError("Missing HTTPS Cognito configuration")
            if not info.get("COGNITO_CLIENT_ID"):
                raise ValueError("Missing Cognito client")
            origin = info.get("FLOATING_BRAIN_API_URL", "")
            url = urlparse(origin)
            if url.scheme != "https" or not url.hostname or url.path not in ("", "/"):
                raise ValueError("Missing or invalid API origin")
        elif identifier == base + ".widget" and info.get("FLOATING_BRAIN_API_URL") != origin:
            raise ValueError("Widget and app API origins differ")
        privacy = plistlib.loads((bundle / "PrivacyInfo.xcprivacy").read_bytes())
        if not any(row["NSPrivacyAccessedAPIType"] == "NSPrivacyAccessedAPICategoryUserDefaults" and
                   "1C8F.1" in row["NSPrivacyAccessedAPITypeReasons"]
                   for row in privacy.get("NSPrivacyAccessedAPITypes", [])):
            raise ValueError(f"Missing shared defaults reason in {bundle.name}")
    if ids != {base, base + ".widget", base + ".share"}:
        raise ValueError("Bundle identifiers must match the app family")
    if len(versions) != 1 or not all(versions.copy().pop()):
        raise ValueError("Bundle version or build number mismatch")
    version, build = versions.pop()
    print(f"Verified app and two extensions, version {version} build {build}, privacy manifests and configuration.")
    print("Signing, Apple processing and privacy answers require separate validation.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("archive", type=Path)
    check(parser.parse_args().archive)
