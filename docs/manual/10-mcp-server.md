# Rigor MCP Server — AI Agent Integration

`rigor mcp` is the Model Context Protocol (MCP) server bundled with `rigortype`. It exposes Rigor's analysis tools as JSON-RPC 2.0 tool calls over newline-delimited stdio so AI coding assistants (Claude Code, Cursor, Cline, VS Code Copilot Chat, and others) can call Rigor directly.

## MCP vs LSP — choosing the right integration

Both `rigor lsp` and `rigor mcp` expose the same underlying engine; the difference is the consumer.

| | `rigor lsp` | `rigor mcp` |
|---|---|---|
| Protocol | Language Server Protocol | Model Context Protocol |
| Consumer | Your editor | An AI coding agent |
| Interaction | Continuous (diagnostics on edit/save) | On-demand (agent calls a tool) |
| Transport | stdio (TCP queued) | stdio (HTTP queued) |
| When to use | Editor integration | AI-assisted development |

There is no conflict in running both simultaneously.

## Tools at a glance

All tools are read-only; write-side operations (`rigor init`, `rigor baseline generate`, `rigor sig-gen --write`) are excluded. See [Tool reference](#tool-reference) for arguments and CLI equivalents.

## Prerequisites

The only prerequisite is **`rigor` on your `PATH`** (see [Installing Rigor](01-installation.md); `mise` shims are recommended so agents that do not inherit your shell environment can find `rigor`). Do **not** add `rigortype` to your project's `Gemfile`.

## CLI

```sh
rigor mcp [--transport=stdio] [--config=PATH] [--no-skills]
```

- `--transport=stdio` — default and only v1 transport (HTTP is queued for v2).
- `--config=PATH` — session-level default config path (per-call `config` overrides it; a missing path returns `isError: true`). Without either, `Configuration.discover` walks `.rigor.yml` / `.rigor.dist.yml` from the working directory.
- `--no-skills` — serve tools only, without [bundled skills](#bundled-skills-over-mcp).

Exit codes: `0` (clean shutdown on stdin EOF), `64` (unknown `--transport`).

## Client wiring

### Claude Desktop

Add to `~/Library/Application Support/Claude/claude_desktop_config.json` (macOS) or `%APPDATA%\Claude\claude_desktop_config.json` (Windows), then restart Claude Desktop (add `"--config=/path/to/project/.rigor.yml"` to `args` to pin a config):

```json
{
  "mcpServers": {
    "rigor": {
      "command": "rigor",
      "args": ["mcp"]
    }
  }
}
```

### Claude Code CLI

Register at user scope, or commit `.mcp.json` in the project root using the JSON block above:

```sh
claude mcp add --scope user rigor -- rigor mcp
```

Claude Code also loads Rigor's bundled skills from the server; see [Bundled skills over MCP](#bundled-skills-over-mcp).

### Cursor

Add the same `mcpServers.rigor` JSON block to `.cursor/mcp.json` (project) or `~/.cursor/mcp.json` (user).

### Cline (VS Code extension)

Add Name `rigor`, Command `rigor`, Args `["mcp"]` via Cline → MCP Servers → Add Server → Custom, or add the `mcpServers.rigor` JSON block to `cline_mcp_settings.json`.

### Generic / custom MCP client

`rigor mcp` speaks the [MCP stdio transport](https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/stdio): one JSON-RPC 2.0 message per `\n`-terminated line, no `Content-Length` framing. It supports both the stateless `2026-07-28` revision (`server/discover` and `_meta["io.modelcontextprotocol/protocolVersion"]`) and the legacy `2024-11-05` `initialize` handshake. Notifications carry no `id` and produce no response. See [`docs/internal-spec/mcp.md`](../internal-spec/mcp.md) for the wire contract.

## Bundled skills over MCP

`rigor mcp` serves Rigor's bundled Agent Skills (`rigor skill`) over the MCP Skills extension (`io.modelcontextprotocol/skills`), so skills always match the installed `rigor` binary.

In Claude Code (v2.1.331+), skills appear as `rigor:<skill>` (e.g. `/rigor:rigor-next-steps`) in terminal, JetBrains, and local Desktop sessions, subject to Claude Code's [MCP skills requirements](https://code.claude.com/docs/en/mcp#use-skills-from-mcp-servers) (not offered in cloud sessions, `claude -p`, remote-control server mode, GitHub Actions, or the Agent SDK).

- **Launch `rigor` directly.** Slow wrappers (`bundle exec`, `nix develop`, `npx`) can cause Claude Code to fall back to the legacy protocol and skip skills. Check `/mcp` for a **Protocol** row; reconnect with `MCP_PROTOCOL_NEGOTIATION=auto` if needed.
- **Turning skills off:** pass `--no-skills`, or deny `Skill(mcp__rigor__*)` in Claude Code.
- **Avoid duplicates:** if you also installed skills locally (e.g. via `npx skills`), remove the local copies where `rigor:` skills are active.

## Tool reference

For full flag semantics and output schemas, see the [CLI reference](02-cli-reference.md) and [`docs/internal-spec/mcp.md`](../internal-spec/mcp.md).

| Tool | Required args | Optional args | CLI equivalent | Notes |
|---|---|---|---|---|
| `rigor_check` | — | `paths`, `config` | `rigor check --format json` | JSON diagnostics report |
| `rigor_type_of` | `file`, `line`, `col` | `config` | `rigor type-of --format json` | 1-based `line` and `col` |
| `rigor_triage` | — | `paths`, `top` (`10`), `config` | `rigor triage --format json` | Rule distribution, `selectors`, `hotspots`, `hints` |
| `rigor_lens` | `files` | `config` | `rigor lens --format json` | Experimental `lens/v0` declaration map |
| `rigor_definition` | `target` | `overrides`, `config` | `rigor definition --format json` | Experimental `navigation/v0` definition sites |
| `rigor_references` | `target` | `limit`, `offset`, `mentions`, `verdict`, `deadline`, `config` | `rigor references --format json` | Experimental `navigation/v0` name ledger |
| `rigor_symbols` | `query` | `limit`, `offset`, `config` | `rigor symbols --format json` | Experimental `navigation/v0` declaration search |
| `rigor_annotate` | `file` | `config` | `rigor annotate --no-color` | Plain-text Ruby source with `#=>` comments |
| `rigor_sig_gen` | — | `paths`, `params` (`"untyped"` \| `"observed"`), `config` | `rigor sig-gen --print --format json` | Candidate RBS skeletons |
| `rigor_explain` | — | `rule` | `rigor explain --format json` | Rule ID, alias, family prefix, or omit for full catalog |
| `rigor_coverage` | — | `paths`, `config` | `rigor coverage --format json` | Precision-tier breakdown |

- **Navigation** ([Finding definitions and references](20-navigating-code.md)): `target` is a symbol (`Foo#bar`, `Foo.baz`; `rigor_definition` also takes `Foo`) or `FILE:LINE:COL`. A refused or ambiguous answer is a normal result (`isError: false`) whose document gives the `reason` or `candidates`. In a `rigor_references` answer, unresolved rows are not proven non-callers, and no rows is not evidence that a method is unused; `not_seen` lists what was never searched. `rigor_symbols` finds declarations by part of a name (`query`), and a printed name is a `target` as is for the other two (`rigor_references` takes methods only), though either may still refuse it: `rigor_definition` refuses a value constant and an `attr_*` or `define_method` name, `rigor_references` a class, a constant or an operator; no rows is not evidence that a name does not exist, and its `not_seen` lists what is never listed. The first of these three calls builds the project world, which can take tens of seconds on a large project; the server keeps one world in memory, so later calls with the same `config` skip that cost. Every call checks the configuration, lockfiles, signatures, `pre_eval:` files, plugin inputs and sources on disk, and rebuilds or re-reads what changed, so an edit is seen by the next call. A call with another `config` rebuilds, and so does an edit to source under a plugin that declares methods from it (such as `rigor-devise` or `rigor-dry-struct`); under `dependencies.source_inference` every call rebuilds. `rigor_references` still types the files that spell the name on each call.
- **One call at a time:** the server answers requests in the order they arrive and nothing else while a tool call runs. A call has no time limit, and `notifications/cancelled` does not stop it. `deadline` on `rigor_references` limits only the typing of other files, not the whole call.
- **`config_warnings`:** `rigor_check` includes configuration warnings in its own JSON payload; every other tool accepting `config` appends a second `text` content block `{"config_warnings": [...]}` when warnings exist.
- **Schema notices:** `rigor_type_of` and `rigor_explain` append a trailing `text` block with their CLI deprecation notice for the upcoming `{ "schema_version": 1, ... }` wrapper.
- **`isError`:** `false` on normal completion (even when diagnostics are found or `rigor_check` receives a missing path); `true` on usage/runtime failures (e.g. unreadable `config`, or `rigor_coverage` with no Ruby files to measure).

## Troubleshooting

**The MCP server starts but the client shows no tools.**
Test the handshake directly:

```sh
echo '{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"test","version":"0"}}}' | rigor mcp
```

If that fails, `rigor` is not on `PATH` (see [Installing Rigor](01-installation.md)).

**Claude Code shows `rigor_*` tools but no `rigor:` skills.**
Verify `claude --version` is 2.1.331+ and the session supports MCP skills, check `/mcp` for a **Protocol** row (avoid slow `bundle exec` / `nix develop` wrappers and reconnect with `MCP_PROTOCOL_NEGOTIATION=auto`), and ensure `--no-skills` was not passed.

**`rigor_check` / `rigor_triage` return empty diagnostics, or `rigor_lens` reports `outside_project`.**
`Configuration.discover` runs from the server's working directory. Pass `--config=/path/to/project/.rigor.yml` in `args` or pass absolute `paths` in the tool call.

**`rigor_type_of` reports `isError: true`.**
Pass an exact, readable on-disk path (prefer absolute paths from AI agents).

**First call is slow, subsequent calls are fast.**
The first call cold-boots the Ruby `require` cache and RBS environment (warm `.rigor/cache` from `rigor check` speeds this up):

| Tool | Cold (first call) | Warm (subsequent calls) |
|---|---|---|
| `rigor_explain` | < 200 ms | < 5 ms |
| `rigor_type_of` | ~1.5 s | ~200 ms |
| `rigor_check` (small project) | ~2 s | ~500 ms |
| `rigor_triage` (small project) | ~2 s | ~700 ms |
