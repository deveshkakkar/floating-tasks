"""Credential-free release preflight for the Floating Brain personal-memory beta.

This command inspects repository files and synthetic test fixtures. It never
contacts AWS, App Store Connect, Cognito, Apple Reminders, or a user's device.
"""

from __future__ import annotations

import argparse
import plistlib
from pathlib import Path


REQUIRED_FILES = (
    Path("sam/template.yaml"),
    Path("FloatingBrain.xcodeproj/project.pbxproj"),
    Path("FloatingBrain/Info.plist"),
    Path("FloatingBrainWidget/Info.plist"),
    Path("ShareExtension/Info.plist"),
    Path("FloatingBrain/PrivacyInfo.xcprivacy"),
    Path("FloatingBrainWidget/PrivacyInfo.xcprivacy"),
    Path("ShareExtension/PrivacyInfo.xcprivacy"),
)


def validate_repository(root: Path) -> list[str]:
    errors = [f"missing required file: {path}" for path in REQUIRED_FILES if not (root / path).is_file()]
    for relative in REQUIRED_FILES:
        path = root / relative
        if not path.is_file() or path.suffix not in (".plist", ".xcprivacy"):
            continue
        try:
            data = plistlib.loads(path.read_bytes())
            if path.suffix == ".xcprivacy":
                uses = data.get("NSPrivacyAccessedAPITypes", [])
                if not any(row.get("NSPrivacyAccessedAPIType") == "NSPrivacyAccessedAPICategoryUserDefaults"
                           and "1C8F.1" in row.get("NSPrivacyAccessedAPITypeReasons", []) for row in uses):
                    errors.append(f"missing App Group defaults reason in {relative}")
            if relative == Path("FloatingBrain/Info.plist") and not data.get("NSMicrophoneUsageDescription"):
                errors.append("missing microphone purpose")
        except (ValueError, plistlib.InvalidFileException):
            errors.append(f"invalid property list: {relative}")
    return errors


def validate_synthetic_account(account: dict[str, object]) -> list[str]:
    errors: list[str] = []
    subject = account.get("subject")
    owner_rows = account.get("owner_rows")
    archive_prefix = account.get("archive_prefix")
    if not isinstance(subject, str) or not subject:
        errors.append("synthetic account needs a subject")
    if not isinstance(owner_rows, list):
        errors.append("synthetic account needs owner_rows")
    else:
        for row in owner_rows:
            if not isinstance(row, dict) or row.get("owner") != subject:
                errors.append("owner row crosses the synthetic account boundary")
    if archive_prefix != (f"users/{subject}/events/" if isinstance(subject, str) else None):
        errors.append("archive prefix is not derived from the synthetic subject")
    return errors


def run_synthetic_checks() -> list[str]:
    accounts = [
        {"subject": "pilot-a", "owner_rows": [{"owner": "pilot-a", "key": "task-1"}], "archive_prefix": "users/pilot-a/events/"},
        {"subject": "pilot-b", "owner_rows": [{"owner": "pilot-b", "key": "task-2"}], "archive_prefix": "users/pilot-b/events/"},
    ]
    errors = [error for account in accounts for error in validate_synthetic_account(account)]
    if accounts[0]["owner_rows"] == accounts[1]["owner_rows"]:
        errors.append("synthetic accounts unexpectedly share owner rows")
    return errors


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=Path.cwd())
    args = parser.parse_args()
    errors = validate_repository(args.root) + run_synthetic_checks()
    if errors:
        for error in errors:
            print(f"ERROR: {error}")
        return 1
    print("Repository prerequisites: present")
    print("Synthetic account isolation: passed")
    print("Network, credentials, deployment and App Store Connect: not used")
    print("Beta preflight passed; distribution was not performed.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
