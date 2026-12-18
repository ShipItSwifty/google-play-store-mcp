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
# Each architecture slice is checked on its own, naming the one at fault, and the deployment
# target it was built for is printed for the log.

set -euo pipefail

binary="${1:?usage: $0 <path-to-binary>}"

archs="$(lipo -archs "${binary}")"
status=0
for arch in ${archs}; do
    libraries="$(otool -arch "${arch}" -L "${binary}" | awk '!/:$/ { print $1 }' | sort -u)"
    if [[ -z "${libraries}" ]]; then
        echo "::error::otool listed no libraries for the ${arch} slice of ${binary}" >&2
        status=1
        continue
    fi
    foreign="$(grep -vE '^(/usr/lib/|/System/)' <<<"${libraries}" || true)"
    if [[ -n "${foreign}" ]]; then
        echo "::error::The ${arch} slice of ${binary} links libraries that a user's Mac may not have:" >&2
        echo "${foreign}" >&2
        status=1
    fi
    minos="$(otool -arch "${arch}" -l "${binary}" | awk '/LC_BUILD_VERSION/ { found = 1 } found && /minos/ { print $2; exit }')"
    echo "${arch}: minos ${minos:-unknown}"
done

if [[ "${status}" -ne 0 ]]; then
    exit "${status}"
fi
echo "${binary} links only system libraries."
