#!/bin/sh
#
# check-launcher.sh — the plugin launcher must fail closed when approval is requested and the
# installed server cannot ask for it.
#
# Usage:
#   scripts/check-launcher.sh
#
# Runs the launcher against fake `google-play-store-mcp` executables on PATH: one like 0.3.0,
# whose help never mentions approval, one like the current server, and none at all.

set -eu

root="$(cd "$(dirname "$0")/.." && pwd)"
launcher="${root}/plugins/google-play-store/scripts/start-server.sh"
work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

mkdir -p "${work}/old" "${work}/new" "${work}/none"
cat >"${work}/old/google-play-store-mcp" <<'SERVER'
#!/bin/sh
case "$1" in
--help) echo "Optional: GOOGLE_PLAY_ENABLE_WRITES=1 enables write tools." ;;
*) echo "SERVER STARTED" ;;
esac
SERVER
cat >"${work}/new/google-play-store-mcp" <<'SERVER'
#!/bin/sh
case "$1" in
--help) echo "Optional: GOOGLE_PLAY_REQUIRE_APPROVAL=1 asks for approval before each enabled write." ;;
*) echo "SERVER STARTED" ;;
esac
SERVER
chmod +x "${work}/old/google-play-store-mcp" "${work}/new/google-play-store-mcp"

failures=0

# expect <name> <server dir> <approval value> <started|refused>
expect() {
    name="$1"
    dir="$2"
    value="$3"
    want="$4"
    status=0
    output="$(PATH="${dir}:/usr/bin:/bin" GOOGLE_PLAY_REQUIRE_APPROVAL="${value}" "${launcher}" 2>&1)" || status=$?
    if [ "${want}" = started ]; then
        if [ "${status}" -eq 0 ] && [ "${output}" = "SERVER STARTED" ]; then
            echo "ok   ${name}"
            return
        fi
    else
        if [ "${status}" -ne 0 ] && ! printf '%s' "${output}" | grep -q 'SERVER STARTED'; then
            echo "ok   ${name}"
            return
        fi
    fi
    echo "FAIL ${name}: wanted ${want}, got exit ${status}: ${output}" >&2
    failures=$((failures + 1))
}

for value in 1 true TRUE yes " Yes " on garbage; do
    expect "old server refused when approval is '${value}'" "${work}/old" "${value}" refused
    expect "missing server refused when approval is '${value}'" "${work}/none" "${value}" refused
    expect "current server started when approval is '${value}'" "${work}/new" "${value}" started
done
for value in "" 0 false FALSE no " no "; do
    expect "old server started when approval is '${value}'" "${work}/old" "${value}" started
    expect "current server started when approval is '${value}'" "${work}/new" "${value}" started
done

unset_status=0
unset_output="$(env -u GOOGLE_PLAY_REQUIRE_APPROVAL PATH="${work}/old:/usr/bin:/bin" "${launcher}" 2>&1)" || unset_status=$?
if [ "${unset_status}" -eq 0 ] && [ "${unset_output}" = "SERVER STARTED" ]; then
    echo "ok   old server started when approval is unset"
else
    echo "FAIL old server started when approval is unset: exit ${unset_status}: ${unset_output}" >&2
    failures=$((failures + 1))
fi

if [ "${failures}" -ne 0 ]; then
    echo "${failures} launcher check(s) failed." >&2
    exit 1
fi
echo "Launcher checks passed."
