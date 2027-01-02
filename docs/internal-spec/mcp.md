# `rigor mcp`: the MCP Server

Status: **Draft, binding on the implementation.** Authoritative specification for `rigor mcp` ([ADR-33](../adr/33-mcp-server.md); user guide: [manual ch. 10](../manual/10-mcp-server.md)). Changes to this behaviour MUST update this page in the same PR.

Keywords MUST, MUST NOT, SHOULD, and MAY follow [RFC 2119](https://www.rfc-editor.org/rfc/rfc2119).

## Non-Contract Surfaces

Clients MUST NOT depend on: JSON-RPC error `message` text, tool `description` wording, exact `ttlMs` integer value, JSON key or argv option order, `serverInfo.version` beyond matching `Rigor::VERSION`, or responses to malformed client requests except where specified.

## Invocation and Transport

```text
rigor mcp [--transport=stdio] [--config=PATH] [--no-skills]
```

- `--transport`: `stdio` only (others exit `64`). `--config=PATH`: missing file exits `64` at boot. `--no-skills`: disables [§ Skills](#skills). Runs until stdin EOF (`exit 0`), keeping loaded Ruby/gem code in process across calls.
- **Stdio JSON-RPC 2.0:** Newline-delimited JSON on stdin/stdout (no `Content-Length`). Stdout MUST carry only JSON-RPC response lines; logs go to stderr. Requests execute sequentially; every request with a non-null `id` gets one response; notifications (absent/`null` `id`) receive none.
- **Error resilience:** Invalid JSON (`-32700`), non-objects / invalid `id` (`-32600`), unknown methods (`-32601`), invalid params (`-32602`), and handler/JSON-encoding exceptions (`-32603`) MUST return errors and continue reading (`SystemExit` / `Interrupt` propagate).

## Protocol Eras (Per-Request)

Era is chosen **per request with no handshake state**:
- **2026-07-28:** `method == "server/discover"` OR (`method != "initialize"` and `params._meta["io.modelcontextprotocol/protocolVersion"]` is present). Validates string `protocolVersion` (`-32602`), membership in `SUPPORTED_VERSIONS` (`["2026-07-28"]`, else `-32022` with `data: {supported, requested}`), and object `_meta["io.modelcontextprotocol/clientCapabilities"]` (`-32602`). Successful results include `resultType: "complete"` and `_meta["io.modelcontextprotocol/serverInfo"]` (`{"name": "rigor", "version": <Rigor::VERSION>}`).
- **Legacy:** All other requests (incl. `initialize`, returning `protocolVersion: "2024-11-05"`, `capabilities: {"tools": {"listChanged": false}}`, `serverInfo`).

## Methods and Skills Extension

| Method | Legacy | 2026-07-28 | Result |
| --- | --- | --- | --- |
| `initialize` | yes | — | Legacy capabilities & `serverInfo` |
| `server/discover` | — | yes | `supportedVersions`, `capabilities` (`tools.listChanged: false`, `resources`, `extensions["io.modelcontextprotocol/skills"]`), `ttlMs`, `cacheScope: "public"` |
| `ping` | yes | yes | `{}` (+ 2026-07-28 envelope) |
| `tools/list` | yes | yes | `{"tools": [...]}` (+ 2026-07-28 envelope & `ttlMs`/`cacheScope`) |
| `tools/call` | yes | yes | [§ Tool Results](#tool-results) (+ 2026-07-28 envelope) |
| `skills/list`, `skills/get`, `resources/list`, `resources/read` | — | yes (unless `--no-skills`) | [§ Skills](#skills) (`ttlMs` + `cacheScope: "public"`) |

`--no-skills` omits `resources` and `extensions` from `server/discover` and returns `-32601` for skills/resources methods.

### Skills

Serves `<gem root>/skills/<name>/{SKILL.md,references/*.md}` over `io.modelcontextprotocol/skills` ([ADR-33](../adr/33-mcp-server.md) WD10), with settings `{}` (`directoryRead` not offered; `resources/directory/read` returns `-32601`). Files must be valid UTF-8 and `SKILL.md` must carry YAML frontmatter with string `description` and `name == <dir>`. Non-null `cursor` on `skills/list` or `resources/list` and unknown `uri` on `skills/get` or `resources/read` return `-32602` (`data.uri`). All responses carry the 2026-07-28 envelope, `ttlMs`, and `cacheScope: "public"`:

- **`skills/list`:** `{"skills": [<entry>, ...]}` (no `nextCursor`), where each `<entry>` has `uri` (`skill://<name>/SKILL.md`), `frontmatter` (all-string parsed YAML fields), and `resources` (`SKILL.md` first, each `{uri, digest: "sha256:<64 hex>", size}`).
- **`skills/get`:** `{"uri": <SKILL.md URI>}` → `{"skill": <entry>}`.
- **`resources/list`:** `{"resources": [{uri, name, mimeType: "text/markdown", size}, ...]}` (`SKILL.md` named by `name` with `description`; reference files named by path under `skills/`).
- **`resources/read`:** `{"uri": <served URI>}` → `{"contents": [{"uri", "mimeType": "text/markdown", "text"}]}`.

## Tools

`tools/list` is identical across eras (`name`, `description`, `inputSchema`). Every tool is read-only (no project-tree writes; cache-dir writes allowed) and runs `<prefix> [options] -- [operands]` matching CLI output on disk:

| Tool | Command prefix | Option properties | Operand properties (`required`) |
| --- | --- | --- | --- |
| `rigor_check` | `check --format=json --no-stats` | `config` | `paths` (each) |
| `rigor_type_of` | `type-of --format=json` | `config` | `file`, `line`, `col` as `FILE:LINE:COL` (**all**) |
| `rigor_triage` | `triage --format=json` | `config`, `top` | `paths` (each) |
| `rigor_lens` | `lens --format=json` | `config` | `files` (each, **required**) |
| `rigor_definition` | `definition --format=json` | `config`, `overrides` | `target` (**required**) |
| `rigor_references` | `references --format=json` | `config`, `limit`, `offset`, `verdict`, `deadline`, `mentions` | `target` (**required**) |
| `rigor_symbols` | `symbols --format=json` | `config`, `limit`, `offset` | `query` (**required**) |
| `rigor_annotate` | `annotate --no-color` | `config` | `file` (**required**) |
| `rigor_sig_gen` | `sig-gen --print --format=json` | `config`, `params` | `paths` (each) |
| `rigor_explain` | `explain --format=json` | — | `rule` (if given) |
| `rigor_coverage` | `coverage --format=json` | `config` | `paths` (each) |

Non-object `arguments` or missing required args return `-32602`.

### Navigation Tools and Held World

`rigor_definition`, `rigor_references`, and `rigor_symbols` return their `navigation/v0` JSON ([`navigation.md`](navigation.md); exit `0`/`1`/`2` with JSON → `isError: false`; exit `64`/`70` or `1` without JSON → `isError: true`). Tool descriptions MUST include the ADR-142 `not_seen` caveats.

- **Held world:** The server holds at most one in-memory project world keyed by `(cwd, config path)` for these three tools. Before reusing it, a call MUST revalidate config content, world key (lockfiles, gem/project signatures, `pre_eval:`, gated features), `language-server.md` file/plugin listings, and configured-file digests (never trusting whole-second mtimes without byte verification, #1586; always rebuilding on configured-file edits when plugins declare `heredoc_templates`/`trait_registries`/`nested_class_templates` or when `dependencies.source_inference` is non-empty). Fatal/exit-70 calls drop the held world; no typed file is retained across calls.

### Configuration & Regular-File Guard

Config selection: (1) call's non-blank `config` arg, (2) `--config=PATH`, (3) cwd `.rigor.yml`/`.rigor.dist.yml`. Every config, `includes:`, `baseline:`, and `signature_paths:` file MUST be a regular file (preventing FIFO/stdin hangs on the JSON-RPC stream, else `isError: true`).

## Tool Results

Valid `tools/call` responses return `{"content": [<text>, ...], "isError": <boolean>}`:
- `content[0]`: stdout if non-empty, else stderr.
- `isError`: `true` iff exit is `64`, `70`, or non-zero with empty stdout.
- Optional trailing `text` blocks (clients MUST tolerate unknown trailing blocks): (1) `{"config_warnings": [...]}` for config-taking tools when Tier-3 warnings exist, (2) `rigor_type_of`/`rigor_explain` JSON shape notices, (3) `rigor_coverage` stderr notices.
