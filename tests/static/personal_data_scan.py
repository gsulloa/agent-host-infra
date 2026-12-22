#!/usr/bin/env python3
"""Personal-data guard for tracked files (issue #33).

Usage: personal_data_scan.py <repo-root>

Scans the files Git tracks (the index, so staged new files count) and prints
"<path>:<line>: <kind>" for each finding, never the matched value.
Exit status: 0 clean, 1 findings, 2 usage or Git error.
"""

import os
import re
import subprocess
import sys

# Temporary exclusions for sibling issues; delete each one when it merges.
EXCLUDED_PREFIXES = (".claude/plans/",)  # #31 removes the committed plans.
KIND_EXCLUSIONS = {"aws-profile": frozenset({"scripts/check-codex.py"})}  # #32
# Provider lock files hold base64 hashes that may contain 12-digit runs.
ACCOUNT_SKIP_SUFFIX = ".terraform.lock.hcl"

NAME = r"[A-Za-z0-9._-]"
LOCAL_PATH = re.compile(
    rf"/Users/(?!Shared(?!{NAME})){NAME}+"
    rf"|/home/(?!(?:agent|ubuntu|ssm-user|ec2-user)(?!{NAME})){NAME}+"
)
PROFILE = re.compile(
    r"(?:\bAWS_PROFILE['\"]?\s*[=:]\s*|--profile(?:\s+|=|['\"],\s*)"
    r"|^\s*profile\s*=\s*|\[profile\s+)['\"]?([A-Za-z0-9_.@+<>-]+)"
)
PLACEHOLDER_PROFILES = frozenset(
    {"example", "default", "FAKE", "FAKE_PROFILE", "<perfil>", "<profile>"}
)
EMAIL = re.compile(
    r"(?<![A-Za-z0-9._%+-])([A-Za-z0-9._%+-]+)@"
    r"([A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,})(?![A-Za-z0-9-])"
)
URL_USERINFO = re.compile(r"[A-Za-z][A-Za-z0-9+.-]*://[^/@\s]*@")
ASSET_SUFFIXES = frozenset({"png", "jpg", "jpeg", "gif", "svg", "webp", "ico"})
ACCOUNT = re.compile(r"(?<![A-Za-z0-9.])[0-9]{12}(?![A-Za-z0-9])")
TOUCH_TIMESTAMP = re.compile(r"touch\s+-t\s+$")
INSTANCE = re.compile(r"(?<![A-Za-z0-9-])i-(?:[0-9a-f]{17}|[0-9a-f]{8})(?![A-Za-z0-9])")
INSTANCE_PLACEHOLDERS = frozenset({"i-0123456789abcdef0", "i-1234567890abcdef0"})
FUNCTION_URL = re.compile(r"(?<![A-Za-z0-9])[a-z0-9]{32}\.lambda-url\.[a-z0-9-]+\.on\.aws")


def email_allowed(local, domain):
    local, labels = local.lower(), domain.lower().split(".")
    return (
        local in {"git", "noreply", "no-reply"}  # git@github.com:org/repo remotes
        or any("noreply" in label for label in labels)
        or "example" in labels
        or labels[-1] in {"invalid", "test", "localhost", "example"}
        or labels[-1] in ASSET_SUFFIXES  # icon@2x.png
    )


def account_allowed(match, line):
    value = match.group(0)
    return (
        value == "123456789012"  # AWS documentation placeholder
        or len(set(value)) == 1
        or re.fullmatch(r"[1-9]0{11}", value) is not None
        or TOUCH_TIMESTAMP.search(line[: match.start()]) is not None
    )


def line_kinds(rel, line):
    kinds = set()
    if LOCAL_PATH.search(line):
        kinds.add("local-path")
    for m in PROFILE.finditer(line):
        value = m.group(1)
        if value not in PLACEHOLDER_PROFILES and not value.startswith(("var.", "local.")):
            kinds.add("aws-profile")
    for m in EMAIL.finditer(URL_USERINFO.sub("URL://", line)):
        if not email_allowed(m.group(1), m.group(2)):
            kinds.add("email")
    if not rel.endswith(ACCOUNT_SKIP_SUFFIX):
        if any(not account_allowed(m, line) for m in ACCOUNT.finditer(line)):
            kinds.add("account-id")
    if any(m.group(0) not in INSTANCE_PLACEHOLDERS for m in INSTANCE.finditer(line)):
        kinds.add("instance-id")
    if FUNCTION_URL.search(line):
        kinds.add("function-url")
    return sorted(k for k in kinds if rel not in KIND_EXCLUSIONS.get(k, ()))


def scan(root):
    listing = subprocess.run(
        ["git", "-C", root, "ls-files", "-z"], check=True, capture_output=True
    ).stdout
    findings = []
    for raw in listing.split(b"\0"):
        rel = raw.decode("utf-8", "surrogateescape")
        if not rel or rel.startswith(EXCLUDED_PREFIXES):
            continue
        path = os.path.join(root, rel)
        if os.path.islink(path) or not os.path.isfile(path):
            continue
        with open(path, "rb") as handle:
            data = handle.read()
        if b"\0" in data:
            continue
        for lineno, line in enumerate(data.decode("utf-8", "replace").splitlines(), 1):
            findings.extend(f"{rel}:{lineno}: {kind}" for kind in line_kinds(rel, line))
    return findings


def main(argv):
    if len(argv) != 2:
        print("usage: personal_data_scan.py <repo-root>", file=sys.stderr)
        return 2
    try:
        findings = scan(argv[1])
    except (OSError, subprocess.CalledProcessError) as error:
        print(f"personal-data scan failed: {type(error).__name__}", file=sys.stderr)
        return 2
    for finding in findings:
        print(finding)
    return 1 if findings else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
