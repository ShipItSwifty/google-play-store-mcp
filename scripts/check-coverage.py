#!/usr/bin/env python3
"""Check that guides/tools.md accounts for every Google API method in scripts/play-api-methods.txt.

Each method id must be the first cell of exactly one row of a coverage table, in backticks:
| `androidpublisher.edits.tracks.update` | `play_update_rollout` ... |
A row naming a method that is not in the list, or a play_ tool the server does not define, fails too.
Needs no network and no build.
"""

import os
import re
import sys

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")


def read(path):
    with open(os.path.join(ROOT, path)) as handle:
        return handle.read()


methods = [
    line.strip()
    for line in read("scripts/play-api-methods.txt").splitlines()
    if line.strip() and not line.startswith("#")
]
guide = read("guides/tools.md")

TOOLS = os.path.join("Sources", "GooglePlayMCPServer", "Tools")
tools = set()
for source in sorted(os.listdir(os.path.join(ROOT, TOOLS))):
    if source.endswith(".swift"):
        tools |= set(re.findall(r'name: "(play_[a-z_]+)"', read(os.path.join(TOOLS, source))))

rows = {}
errors = []
for number, line in enumerate(guide.splitlines(), start=1):
    match = re.match(r"\|\s*`((?:androidpublisher|playdeveloperreporting)\.[A-Za-z0-9_.]+)`\s*\|(.*)\|\s*$", line)
    if not match:
        continue
    method, rest = match.group(1), match.group(2)
    rows.setdefault(method, []).append(number)
    if not rest.strip():
        errors.append(f"guides/tools.md:{number}: {method} has no tool or reason")
    for tool in sorted(set(re.findall(r"\bplay_[a-z_]+\b", rest)) - tools):
        errors.append(f"guides/tools.md:{number}: {method} names unknown tool {tool}")

if len(set(methods)) != len(methods):
    errors.append("scripts/play-api-methods.txt lists a method more than once")
for method in methods:
    lines = rows.get(method, [])
    if not lines:
        errors.append(f"guides/tools.md has no coverage row for {method}")
    elif len(lines) > 1:
        errors.append(f"guides/tools.md has {len(lines)} coverage rows for {method} (lines {lines})")
for method in sorted(set(rows) - set(methods)):
    errors.append(f"guides/tools.md has a coverage row for {method}, which is not in scripts/play-api-methods.txt")

if errors:
    print("\n".join(f"error: {message}" for message in errors), file=sys.stderr)
    sys.exit(1)
print(f"coverage checks passed: {len(methods)} methods, each mapped once in guides/tools.md")
