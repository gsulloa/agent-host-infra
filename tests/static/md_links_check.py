#!/usr/bin/env python3
"""Relative link check for tracked Markdown files (issue #34).

Usage: md_links_check.py <repo-root>

Checks inline links and images ([text](target), ![alt](target)) and reference
definitions ([id]: target) in every Markdown file Git tracks (the index, so
staged files count), outside fenced code blocks and inline code spans.
External targets (any URI scheme or //host) are skipped. A relative target must
be a tracked file or a directory that contains tracked files, inside the
repository; a fragment on a Markdown target must match one of its GitHub
heading anchors (or an explicit <a id/name>). A bare #fragment refers to the
same file. Prints "<path>:<line>: <kind> <target>" with kind missing, outside
or anchor. Exit status: 0 clean, 1 findings, 2 usage or Git error.
"""

import os
import posixpath
import re
import subprocess
import sys
from urllib.parse import unquote

EXCLUDED_PREFIXES = (".claude/plans/",)  # local plans are never tracked (#31)
FENCE = re.compile(r"^\s{0,3}(`{3,}|~{3,})")
INLINE_CODE = re.compile(r"(`+).+?\1")
INLINE_LINK = re.compile(
    r"!?\[(?:[^\[\]]|\[[^\[\]]*\])*\]"
    r"\(\s*(<[^>]*>|[^)\s]+)(?:\s+(?:\"[^\"]*\"|'[^']*'))?\s*\)"
)
REFERENCE_DEF = re.compile(r"^\s{0,3}\[[^\]]+\]:\s*(<[^>]*>|\S+)")
SCHEME = re.compile(r"^[A-Za-z][A-Za-z0-9+.-]*:")
HEADING = re.compile(r"^\s{0,3}(#{1,6})\s+(.*?)(?:\s+#+)?\s*$")
HTML_ANCHOR = re.compile(r"<a\s+(?:id|name)=\"([^\"]+)\"")


def read_lines(root, rel):
    path = os.path.join(root, rel)
    if os.path.islink(path) or not os.path.isfile(path):
        return None
    with open(path, "rb") as handle:
        data = handle.read()
    if b"\0" in data:
        return None
    return data.decode("utf-8", "replace").splitlines()


def unfenced(lines):
    """Yield (lineno, line) outside fenced code blocks."""
    fence = None
    for lineno, line in enumerate(lines, 1):
        m = FENCE.match(line)
        if m:
            marker = m.group(1)
            if fence is None:
                fence = marker
            elif marker[0] == fence[0] and len(marker) >= len(fence):
                fence = None
            continue
        if fence is None:
            yield lineno, line


def slug(text):
    """GitHub heading anchor: rendered text, lowercase, punctuation dropped."""
    text = re.sub(r"!?\[([^\]]*)\]\([^)]*\)", r"\1", text)
    text = re.sub(r"<[^>]+>", "", text)
    text = re.sub(r"[^\w\- ]", "", text.strip().lower())
    return text.replace(" ", "-")


def anchors(lines):
    found, seen = set(), {}
    for _, line in unfenced(lines):
        found.update(HTML_ANCHOR.findall(line))
        m = HEADING.match(line)
        if not m:
            continue
        base = slug(m.group(2))
        count = seen.get(base, 0)
        seen[base] = count + 1
        found.add(base if count == 0 else f"{base}-{count}")
    return found


def classify(root, rel, target, tracked, tracked_dirs, cache):
    if target.startswith("<") and target.endswith(">"):
        target = target[1:-1]
    if not target or SCHEME.match(target) or target.startswith("//"):
        return None
    path_part, _, fragment = target.partition("#")
    path_part = unquote(path_part.split("?", 1)[0])
    if path_part.startswith("/"):
        resolved = posixpath.normpath(path_part.lstrip("/") or ".")
    elif path_part:
        resolved = posixpath.normpath(posixpath.join(posixpath.dirname(rel), path_part))
    else:
        resolved = rel
    if resolved == ".." or resolved.startswith("../"):
        return "outside"
    if resolved != "." and resolved not in tracked and resolved not in tracked_dirs:
        return "missing"
    if fragment and resolved in tracked and resolved.lower().endswith(".md"):
        if resolved not in cache:
            cache[resolved] = anchors(read_lines(root, resolved) or [])
        if unquote(fragment) not in cache[resolved]:
            return "anchor"
    return None


def check(root):
    listing = subprocess.run(
        ["git", "-C", root, "ls-files", "-z"], check=True, capture_output=True
    ).stdout
    tracked = {p.decode("utf-8", "surrogateescape") for p in listing.split(b"\0") if p}
    tracked_dirs = set()
    for path in tracked:
        parent = posixpath.dirname(path)
        while parent:
            tracked_dirs.add(parent)
            parent = posixpath.dirname(parent)
    cache, findings = {}, []
    for rel in sorted(tracked):
        if not rel.lower().endswith(".md") or rel.startswith(EXCLUDED_PREFIXES):
            continue
        lines = read_lines(root, rel)
        if lines is None:
            continue
        for lineno, line in unfenced(lines):
            text = INLINE_CODE.sub("", line)
            targets = INLINE_LINK.findall(text)
            m = REFERENCE_DEF.match(text)
            if m:
                targets.append(m.group(1))
            for target in targets:
                kind = classify(root, rel, target, tracked, tracked_dirs, cache)
                if kind:
                    findings.append(f"{rel}:{lineno}: {kind} {target}")
    return findings


def main(argv):
    if len(argv) != 2 or not os.path.isdir(argv[1]):
        print("usage: md_links_check.py <repo-root>", file=sys.stderr)
        return 2
    try:
        findings = check(argv[1])
    except (OSError, subprocess.CalledProcessError) as error:
        print(f"markdown link check failed: {type(error).__name__}", file=sys.stderr)
        return 2
    for finding in findings:
        print(finding)
    return 1 if findings else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
