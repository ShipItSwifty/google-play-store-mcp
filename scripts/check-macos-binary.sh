#!/usr/bin/env bash
#
# check-macos-binary.sh — fail unless a macOS executable loads only system libraries.
#
# Usage:
#   scripts/check-macos-binary.sh <path-to-binary>
#
# A Swift back-deployment library (such as libswiftCompatibilitySpan.dylib) is linked as
# @rpath/... and is found only through the build machine's toolchain, so the Homebrew binary
# would fail to launch on a user's Mac. Every dependency must live in /usr/lib or /System.
# The deployment target each architecture was built for is printed for the log.

set -euo pipefail

binary="${1:?usage: $0 <path-to-binary>}"

# A universal binary prints one unindented "<path> (architecture ...):" header per slice; only
# the tab-indented lines are dependencies.
foreign="$(otool -L "${binary}" | awk '/^[[:space:]]/ {print $1}' | grep -vE '^(/usr/lib/|/System/)' | sort -u || true)"
if [[ -n "${foreign}" ]]; then
    echo "::error::${binary} links libraries that a user's Mac may not have:" >&2
    echo "${foreign}" >&2
    exit 1
fi

otool -l "${binary}" | awk '/LC_BUILD_VERSION/ { found = 1 } found && /minos/ { print "minos " $2; found = 0 }' | sort -u
echo "${binary} links only system libraries."
