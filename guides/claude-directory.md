# Claude directory and MCP 2.0

Requirements checked against the official documentation on September 30, 2026.

## Current submission path

Submit this repository as a **Plugin bundle**, with plugin path `plugins/google-play-store`.
The server uses stdio and a local service account key; it has no hosted MCP endpoint to submit
as a separate connector. Claude Code is the current tool surface. Chat can load the skills
but cannot run the local server. Cowork skips this server because its required credential
configuration has no default.

The plugin includes its manifest, README, MIT license, three skills, and a readable launcher.
Users install the server separately and configure a key file through `userConfig`; the launcher
executes `google-play-store-mcp` from their `PATH`. This avoids an absent bundled executable,
platform-specific binaries in the repository, and automatic downloads. External executable
resolution can still receive a reviewer hold; local CLI validation does not prove directory
acceptance. See the [official checklist](https://claude.com/docs/plugins/pre-submission-checklist).

Bundling `.build/release/google-play-store-mcp` in the plugin is not viable: the local release
binary measures 9.6 MiB, while the portal rejects plugin files over 5 MiB. Smaller compiled executables still receive a
reviewer hold. A future bundled distribution needs supported-platform artifacts, size checks, and a repeatable packaging step.

## Submit for review

1. Merge the plugin changes to `main`. Set `version` in
   `plugins/google-play-store/.claude-plugin/plugin.json` to the release tag before tagging; the
   release workflow fails if they differ, because the field pins installed plugins. The directory
   submission tracks the last release tag, not `main`, so a change reaches the directory only
   through a release.
2. Run `claude plugin validate ./plugins/google-play-store --strict`, and exercise its skills
   in Claude Code with a real account. Local validation checks schema, not directory policy or
   successful Play authentication.
3. Open [the developer portal](https://claude.ai/directory/manage) from the organization that
   should own the listing, using an eligible paid account and a connected GitHub account with
   push access.
4. Select **Plugin bundle**; enter `ShipItSwifty/google-play-store-mcp`, path
   `plugins/google-play-store`, and the last release tag as the branch or tag, not `main`. The
   repository must be public before publishing. A branch follows new commits; a tag stays on its
   commit.
5. Run portal **Validate**, resolve blocking findings, then review the listing, data handling,
   contact email, and terms before submitting. The README describes the local process, Google
   endpoints, review data, and optional writes; use that behavior when answering the form.
6. Follow review feedback and publish the approved version. CLI validation is not approval.
7. At each release, after the release workflow has published the tag, change **Tracked branch or
   tag** on the plugin's **Settings** tab in the portal to the new tag, run validation again on
   it, and publish the update once it passes.

Source: [Submit your plugin](https://claude.com/docs/plugins/submit).

## Protocol support

The server accepts self-contained `2026-07-28` requests with no handshake. Every
modern request must include `params._meta` with:

```json
{
  "io.modelcontextprotocol/protocolVersion": "2026-07-28",
  "io.modelcontextprotocol/clientCapabilities": {}
}
```

`server/discover` reports supported versions, capabilities, instructions, and
identity metadata. Ordinary modern results have `resultType: "complete"`;
cacheable results use `ttlMs: 0` and `cacheScope: "private"` as conservative
defaults, because the advertised catalog depends on the configured write gate.
Older clients continue to use `initialize` and their existing response shapes.
Strict legacy clients must wait for initialization to complete. An unsupported
version answers with `-32022` and the versions the server does support.

Upstream's latest published Swift SDK,
[0.12.1](https://github.com/modelcontextprotocol/swift-sdk/releases), implements
the `initialize`-based revisions only. The package therefore builds a patched copy
of that SDK from `Vendor/swift-sdk` as an internal target; see
[the vendor notes](../Vendor/swift-sdk/README.md) for the scope of the changes.
It also decodes the object-valued experimental capabilities some hosts send
during initialization. A vendored target, unlike a branch or revision dependency,
keeps the libraries installable through a version tag. Return to the upstream SDK
once a release serves both protocol eras.

The server advertises tools only: no resources, prompts, subscriptions,
elicitation, MCP Apps, Tasks, or other extensions. Stdio is the only transport.
HTTP is needed for hosted access from chat, not for the protocol revision itself.

## Hosted connector work

To make Play tools available in chat, build and operate an HTTPS Streamable HTTP endpoint,
implement its request headers and validation, and add authentication between Claude and that
endpoint. Google service account authentication currently authenticates the server **to Google**;
it does not authenticate Claude users to a hosted server. A hosted design needs per-user or
per-organization Play access, isolated credentials, and authorization of package names and write
operations. Artifact uploads also need a hosted file flow instead of a path on the user's machine.

Submit the hosted endpoint as an **MCP connector** and reference its URL from the plugin when
that product exists. Review its authentication and tools against the
[connector checklist](https://claude.com/docs/connectors/building/review-criteria).
