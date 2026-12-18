#!/bin/sh
# Install google-play-store-mcp before enabling the plugin; see README.md.
#
# The plugin and the server are installed separately, so an older server can sit behind a newer
# plugin. A server that predates GOOGLE_PLAY_REQUIRE_APPROVAL ignores it and would run writes
# without the approval prompt the setting promises. Unless approval is explicitly off, refuse to
# start a server whose help does not name the variable.
approval="$(printf '%s' "${GOOGLE_PLAY_REQUIRE_APPROVAL:-}" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')"
case "${approval}" in
'' | 0 | false | no) ;;
*)
    if ! google-play-store-mcp --help 2>/dev/null | grep -q 'GOOGLE_PLAY_REQUIRE_APPROVAL'; then
        echo "google-play-store-mcp: approval for writes is turned on, but the installed server is missing or too old to ask for it. Upgrade it (brew upgrade shipitswifty/tap/google-play-store-mcp) or turn off \"Require approval for each write\"." >&2
        exit 1
    fi
    ;;
esac

# Replace the launcher so stdio and termination belong to the MCP server.
exec google-play-store-mcp
