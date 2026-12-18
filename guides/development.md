# Development and releases

See [AGENTS.md](../AGENTS.md) for the invariants any change must keep (edits never leak, one error
type, `Sendable` throughout, nothing shells out) and the checklist for adding an MCP tool.

```bash
swift build
swift test --enable-code-coverage --no-parallel
scripts/coverage-gate.sh
scripts/check-library-consumer.sh
python3 scripts/check-plugin.py
python3 scripts/check-coverage.py
python3 scripts/embed-skills.py --check
xcrun swift-format lint --recursive --strict --configuration .swift-format Sources Tests
```

Build the documentation as CI does. CI treats documentation warnings as errors, and a doc comment
that documents one parameter must document all of them. This writes to a temporary directory, not
`./docs`:

```bash
DOCS_DIR="$(mktemp -d)"
swift package --allow-writing-to-directory "$DOCS_DIR" generate-documentation \
  --target GoogleAuthKit --target GooglePlayKit \
  --enable-experimental-combined-documentation --warnings-as-errors --disable-indexing \
  --transform-for-static-hosting --hosting-base-path google-play-store-mcp \
  --output-path "$DOCS_DIR"
```

## Smoke test

Drive the built binary over stdio through both protocol eras, `2026-07-28` and the legacy
`initialize` handshake. It needs no credentials and should list read tools only:

```bash
swift build --product google-play-store-mcp
python3 scripts/smoke-mcp.py "$(swift build --show-bin-path)/google-play-store-mcp"
python3 scripts/smoke-http.py "$(swift build --show-bin-path)/google-play-store-mcp"
```

`smoke-http.py` starts the binary with `--http` on a free port and drives the authenticated
loopback transport. Before a tag, also build the release configuration CI builds and run both
scripts against that binary:

```bash
swift build -c release --product google-play-store-mcp
BIN="$(swift build -c release --product google-play-store-mcp --show-bin-path)/google-play-store-mcp"
python3 scripts/smoke-mcp.py "$BIN" && python3 scripts/smoke-http.py "$BIN"
```

For interactive poking, the MCP Inspector works too:
`npx @modelcontextprotocol/inspector .build/debug/google-play-store-mcp`.

## Live tests

The default run is fully mocked. To check the client against a real Play Console account
(read-only — it creates and deletes throwaway edits, and publishes nothing):

```bash
GOOGLE_PLAY_TEST_PACKAGE_NAME=com.example.app \
GOOGLE_PLAY_SERVICE_ACCOUNT_JSON_PATH=./service-account.json \
  swift test --filter LiveGooglePlayTests
```

It skips when those are unset. Adding `GOOGLE_PLAY_LIVE_WRITE_TESTS=1` additionally exercises the
write encoding — a track `PUT` and Play's pre-commit validation, inside an edit that is deleted
rather than committed, so the app does not change. No test uploads an artifact or commits an edit.
The vitals test reads crash and ANR rates, error issues, and anomalies, so the key's Cloud project
also needs the Play Developer Reporting API enabled.

## Coverage

`scripts/coverage-gate.sh` enforces a line-coverage floor over product code only. CI sets
`MIN_LINE_COVERAGE: "85"`; actual coverage is ~94%. Raise the floor as coverage climbs.

## Releasing

Tag with bare SemVer — no `v` prefix:

```bash
git tag -a 0.4.0 -m "Subject line" -m "Release notes: what changed and why."
git push origin 0.4.0
```

Use an annotated tag with a message body: the release workflow publishes the body as the release
notes, and a lightweight tag (`git tag 0.4.0`) gets only auto-generated notes. Bump
`plugins/google-play-store/.claude-plugin/plugin.json` to the same version in the commit being
tagged, or the workflow's plugin-version check fails.

The release workflow stamps the version into `Entry.swift`, builds a macOS universal binary and a
static Linux binary, attests both, and publishes a GitHub release.

Because the version is stamped only in the release build, a binary built from source reports the
placeholder in `Entry.swift` from `--version` and over MCP, not the latest tag. Check the tag you
built from with `git describe --tags`.
