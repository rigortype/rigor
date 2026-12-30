# `rigor mcp`: the MCP server

Status: **Draft, binding on the implementation.** Authoritative specification for `rigor mcp` ([ADR-33](../adr/33-mcp-server.md); user guide: [manual ch. 10](../manual/10-mcp-server.md)). When this page disagrees with the ADR or manual, this page binds. Behaviour changes update this page in the same PR.

[`docs/compatibility.md`](../compatibility.md) covers `rigor mcp` and its flags under the CLI row; the tool catalogue (§ Tools) is not an enumerated row there. Tool payloads follow their underlying CLI command contracts (`lens/v0` stays experimental, [`lens.md`](lens.md)).

The keywords MUST, MUST NOT, SHOULD and MAY are used as in [RFC 2119](https://www.rfc-editor.org/rfc/rfc2119). Text marked *implementation* describes current code and may change without updating this page.

## What is not contract

Clients MUST NOT depend on:

- JSON-RPC error `message` text, or server-written tool result text (`Internal error: …`, `Command exited …`);
- tool and property `description` strings in `tools/list`;
- the exact `ttlMs` value (only that it is a positive integer of milliseconds);
- JSON object key order or tool argv option order;
- server info `version` beyond being the running `Rigor::VERSION`;
- responses to requests violating client MUSTs, except where specified.

## Process and invocation

```text
rigor mcp [--transport=stdio] [--config=PATH] [--no-skills]
```

- `--transport`: `stdio` only (default). Any other value writes to stderr and exits `64` before reading input.
- `--config=PATH`: sets the session default configuration (§ Configuration). Missing files are refused at boot (stderr + exit `64`); loading/validity is checked on tool call.
- `--no-skills`: disables § Skills (`resources` and `extensions` omitted from discovery; skills methods return `-32601`).
- Runs until stdin EOF, then exits `0`.
- One process serves many requests ([ADR-33](../adr/33-mcp-server.md) WD3); loaded Ruby code (Rigor, plugin gems, bundle) is kept across calls and not reloaded. *Implementation:* YJIT is enabled at boot with a 512 MiB memory limit (`RIGOR_YJIT_MEM_SIZE` overrides it): at Ruby's default of 128 MiB a cold `rigor_check` of a Rails application fills it, and some of the calls after that (the first navigation call, `rigor_lens`, `rigor_coverage`) are then far slower than with no JIT ([#4225](https://github.com/rigortype/rigor/issues/4225)).

## Transport

MCP stdio transport: newline-delimited JSON-RPC 2.0 on stdin/stdout, no `Content-Length` framing.

- **Input.** One JSON-RPC message per line; empty lines skipped. Invalid JSON MUST return `-32700` with `"id": null` (parse error messages MUST be scrubbed to valid UTF-8, #3426) and continue reading. Lines with invalid UTF-8 bytes inside JSON strings that still parse are not refused here.
- **Output.** Stdout MUST contain only JSON-RPC responses, one JSON object per line, `\n`-terminated and flushed—even while a tool runs (stray `puts` or option-parser `--help` MUST NOT reach stdout).
- **Stderr** is the server log. *Implementation:* internal errors and failures log there; tool stderr is captured, not forwarded.
- **One response per request.** Every request with a non-null `id` MUST get one response with that `id`. *Implementation:* requests execute sequentially in arrival order, so a `tools/call` delays every later request, `ping` included, until it returns. The server puts no time limit on a call and does not act on `notifications/cancelled`; `rigor_references`' `deadline` bounds only the typing of other files.
- **Notifications.** Messages with no `id` or `"id": null` MUST NOT be answered or alter later requests. *Implementation:* dropped without reading `method`.
- **Malformed messages.** Parsed non-objects (arrays/batches, primitives, `null`) MUST return `-32600` (`"id": null`). `tools/call` with non-object `params` MUST return `-32602` with the request's `id` ([#3411](https://github.com/rigortype/rigor/issues/3411)); absent `params` means `{}`. `jsonrpc` is not checked; clients MUST send `"jsonrpc": "2.0"`.
- **Invalid ids.** An `id` that is not a string, integer, or finite number, or is an invalid UTF-8 string, MUST return `-32600` with `"id": null` (#3426).
- **Failures.** Exceptions during request handling or JSON encoding failures (non-finite numbers, invalid UTF-8) MUST NOT stop the server: return `-32603` (with `id`, or `null` if `id` is invalid), log to stderr, and continue (#3435). Notification failures log with no response. `SystemExit` and `Interrupt` are not caught.

## Protocol eras

The server speaks two eras and MUST choose one **per request, from that request alone** ([ADR-33](../adr/33-mcp-server.md) WD9), with no handshake state.

A request is a **2026-07-28 request** when `method != "initialize"` and either:
- `method == "server/discover"`, or
- `params._meta` is an object containing `"io.modelcontextprotocol/protocolVersion"`.

All other requests (including `initialize` and legacy `_meta` with only `progressToken`) are **legacy requests**.

### 2026-07-28 requests

Before method lookup, a 2026-07-28 request MUST pass in order:
1. `_meta["io.modelcontextprotocol/protocolVersion"]` is a string (else `-32602`).
2. It is in `SUPPORTED_VERSIONS` (`["2026-07-28"]`) (else `-32022` with `data: {"supported": SUPPORTED_VERSIONS, "requested": <string>}`).
3. `_meta["io.modelcontextprotocol/clientCapabilities"]` is an object (else `-32602`).

Every tool is read-only ([ADR-33](../adr/33-mcp-server.md) WD5), so `-32021` is never sent. Every successful 2026-07-28 result MUST include:
- `resultType: "complete"`
- `_meta["io.modelcontextprotocol/serverInfo"]`: `{"name": "rigor", "version": <Rigor::VERSION>}` (preserving other `_meta` keys, with result's own keys winning on collision except for `serverInfo`).

Error responses carry neither envelope field.

### Legacy requests

`initialize` MUST return (regardless of requested `protocolVersion`):

```json
{"protocolVersion": "2024-11-05",
 "capabilities": {"tools": {"listChanged": false}},
 "serverInfo": {"name": "rigor", "version": "<Rigor::VERSION>"}}
```

Legacy results carry no `resultType` or server-info `_meta`.

## Methods

| Method | Legacy | 2026-07-28 | Result |
| --- | --- | --- | --- |
| `initialize` | yes | — (always legacy) | § Legacy requests |
| `server/discover` | — (always 2026-07-28) | yes | § `server/discover` |
| `ping` | yes | yes | `{}`, plus 2026-07-28 envelope |
| `tools/list` | yes | yes | `{"tools": [...]}`, plus 2026-07-28 envelope & § Caching |
| `tools/call` | yes | yes | § Tool calls, plus 2026-07-28 envelope |
| `skills/list`, `skills/get` | — | yes (unless `--no-skills`) | § Skills |
| `resources/list`, `resources/read` | — | yes (unless `--no-skills`) | § Skills |

Any other method MUST return `-32601` (*implementation:* missing `method` also returns `-32601`).

### `server/discover`

```json
{"resultType": "complete",
 "supportedVersions": ["2026-07-28"],
 "capabilities": {"tools": {"listChanged": false},
                  "resources": {},
                  "extensions": {"io.modelcontextprotocol/skills": {}}},
 "ttlMs": 3600000, "cacheScope": "public",
 "_meta": {"io.modelcontextprotocol/serverInfo": {"name": "rigor", "version": "<Rigor::VERSION>"}}}
```

`supportedVersions` MUST equal `SUPPORTED_VERSIONS`. `--no-skills` omits `capabilities.resources` and `capabilities.extensions`. `capabilities.tools.listChanged` is `false` in both eras; the tool list MUST NOT change during a process and `notifications/tools/list_changed` is never sent.

### Caching

`server/discover`, 2026-07-28 `tools/list`, and all § Skills results MUST carry `ttlMs` and `cacheScope: "public"`. `tools/call` results carry neither.

### Extensions

`capabilities.extensions` advertises `io.modelcontextprotocol/skills` (§ Skills) to 2026-07-28 requests only, and MUST be omitted under `--no-skills`. Legacy `initialize` capabilities remain `{"tools": {"listChanged": false}}`.

### Skills

Serves `<gem root>/skills/` over `io.modelcontextprotocol/skills` ([ADR-33](../adr/33-mcp-server.md) WD10), with settings `{}` (`directoryRead` not offered; `resources/directory/read` returns `-32601`).

- **Served set:** Directories in `<gem root>/skills/` containing `SKILL.md`, serving `SKILL.md` and `references/*.md` only. Files must be valid UTF-8 and `SKILL.md` must have YAML front matter with a string `description` and `name == <dir>`. *Implementation:* invalid skills are skipped with a stderr log; the set is snapshotted on first § Skills request for the process lifetime.
- **URIs:** `skill://<name>/SKILL.md` and `skill://<name>/references/<file>.md`.
- **`skills/list`:** `{"skills": [<entry>, ...]}` (with envelope & § Caching), no `nextCursor` (non-null `cursor` → `-32602`). Each entry has `uri`, `frontmatter` (YAML-parsed with all fields; all scalars in bundled skills are strings), and `resources` (`SKILL.md` first, each with `uri`, lowercase hex `sha256:<64 hex>` `digest`, and byte `size`).
- **`skills/get`:** `{"uri": <SKILL.md URI>}` → `{"skill": <entry>}` (envelope & § Caching); any other/missing `uri` → `-32602` with `data.uri`.
- **`resources/read`:** `{"uri": <served URI>}` → `{"contents": [{"uri", "mimeType": "text/markdown", "text"}]}` (envelope & § Caching); any other `uri` → `-32602` with `data.uri`.
- **`resources/list`:** `{"resources": [{uri, name, mimeType: "text/markdown", size}, ...]}` (`SKILL.md` named by front matter `name` with `description`; reference files named by path under `skills/`). Non-null `cursor` → `-32602`.

## Errors

| Code | Sent for |
| --- | --- |
| `-32700` | Invalid JSON line (`"id": null`). |
| `-32600` | Parsed non-request object / batch, or invalid `id` (`"id": null`). |
| `-32601` | Unknown method, or § Skills method in legacy era / under `--no-skills`. |
| `-32602` | 2026-07-28 missing/non-string `protocolVersion` or non-object `clientCapabilities`; non-object `tools/call` `params` or `arguments`; unknown tool or missing required argument; unserved `uri` (`data.uri`); `cursor` on `skills/list` / `resources/list`. |
| `-32022` | Unsupported `protocolVersion` (`data.supported`, `data.requested`). |
| `-32021` | Never sent. |

Analysis failures are tool results with `isError: true`, never JSON-RPC errors.

## Tools

`tools/list` MUST be identical in both eras: each tool has `name`, `description`, and `inputSchema` (`"type": "object"`), with no `title`, `outputSchema`, `annotations`, or `structuredContent`.

Each tool runs its CLI command in-process with stdout/stderr captured ([ADR-33](../adr/33-mcp-server.md) WD4): **output MUST match running that command with that argv from the server's working directory given the already-loaded Ruby code.** On-disk sources, signatures, and configs are read fresh per call (any cross-call cache MUST invalidate on file changes); Ruby/gem code changes require a server restart.

Commands run as `<prefix> [options] -- [operands]` (`--` MUST precede operands; `rigor_explain` without `rule` has neither).

| Tool | Command prefix | Option properties | Operand properties | `required` |
| --- | --- | --- | --- | --- |
| `rigor_check` | `check --format=json --no-stats` | `config` | `paths` (each) | — |
| `rigor_type_of` | `type-of --format=json` | `config` | `file`, `line`, `col` as `FILE:LINE:COL` | `file`, `line`, `col` |
| `rigor_triage` | `triage --format=json` | `config`, `top` → `--top=N` | `paths` (each) | — |
| `rigor_lens` | `lens --format=json` | `config` | `files` (each) | `files` |
| `rigor_definition` | `definition --format=json` | `config`, `overrides` → `--overrides` | `target` | `target` |
| `rigor_references` | `references --format=json` | `config`, `limit`, `offset`, `verdict`, `deadline` → `--<name>=V`; `mentions` → `--mentions` | `target` | `target` |
| `rigor_symbols` | `symbols --format=json` | `config`, `limit`, `offset` → `--<name>=V` | `query` | `query` |
| `rigor_annotate` | `annotate --no-color` | `config` | `file` | `file` |
| `rigor_sig_gen` | `sig-gen --print --format=json` | `config`, `params` → `--params=V` | `paths` (each) | — |
| `rigor_explain` | `explain --format=json` | — | `rule` (if given) | — |
| `rigor_coverage` | `coverage --format=json` | `config` | `paths` (each) | — |

Omitting optional operands triggers the CLI's default (`paths:` for `check`/`triage`/`sig_gen`/`coverage`; all rules for `explain`). Write-side commands are excluded ([ADR-33](../adr/33-mcp-server.md) WD5); tools MUST NOT write to the project tree (configured cache-directory writes are allowed).

### Navigation tools

`rigor_definition`, `rigor_references` and `rigor_symbols` return the `navigation/v0` document of their command ([`navigation.md`](navigation.md), [ADR-142](../adr/142-agent-navigation-commands.md)) and add nothing to it. `target` is the command's `TARGET` and `query` its `QUERY`; paths resolve against the server's working directory. An empty `query` is passed on, and is the command's usage error.

For every option property, `null` or absent leaves the flag out, as does `false` for `overrides` and `mentions`. Any other value reaches the command: a value the CLI rejects, or a non-boolean given to `overrides` or `mentions`, is the command's usage error (`isError: true`), never ignored.

The command's exit status maps as in § Tool results: `0` (answered), `1` (refused) and `2` (ambiguous symbol) carry a document and are `isError: false`; `64`, `70`, and `1` without a document (a `target_ruby` the parser does not support) are `isError: true`.

`rigor_references`' `description` MUST say that unresolved rows are not proven non-callers and that an answer with no rows is not evidence a method is unused; `rigor_definition`'s MUST say the latter; `rigor_symbols`' MUST say that no rows is not evidence a name does not exist or is unused, and name `not_seen` ([ADR-142](../adr/142-agent-navigation-commands.md) rule 3). The wording is not contract.

#### The held world

The server process MUST hold at most one project world, for these three tools only ([ADR-142](../adr/142-agent-navigation-commands.md) WD6, [ADR-33](../adr/33-mcp-server.md) § "Amendment 2026-12-24"). No other tool reads it, and the CLI commands run from a shell build and discard their own. It is kept in memory and nothing of it is written to disk; it ends with the process.

The world is keyed by the server's working directory and the configuration file the call loads (§ Configuration). A call with another key drops the held world and builds its own, which becomes the held one.

Every call MUST answer as the command would on the disk state at the time of the call. Before reading a held world, a call:

1. loads the configuration, as the command does, and rebuilds when its content differs;
2. compares the language server's world key: the configuration, `Gemfile.lock` and `rbs_collection.lock.yaml`, installed collection and bundle gem signatures, `signature_paths:` and `core_root:` contents, `pre_eval:` contents, and the gated features the sources require. A change, or a key that cannot be computed, rebuilds;
3. runs the language server's per-request check ([`language-server.md`](language-server.md)): the listing of the configured files, the signature files, and every file a plugin read or listed through its `IoBoundary`. A change rebuilds;
4. folds each configured file by its content digest, so an edited file is walked again, a rewrite that keeps the size and modification time included.

A rebuild MUST also happen on a call that follows an edit to a configured file when a loaded plugin's manifest declares synthesized methods (`heredoc_templates`, `trait_registries` or `nested_class_templates`), and on every call under a non-empty `dependencies.source_inference:`, whose gem sources nothing watches.

A filesystem that keeps whole seconds answers one stat tuple for two same-size writes in one second ([#1586](https://github.com/rigortype/rigor/issues/1586)), so a held call MUST NOT trust a tuple whose modification time is a whole second: a configured, signature or plugin-read file is compared by its bytes, and the required-features scan reads such a file again. A plugin's `:stat` listing row holds tuples and no bytes, so the world is rebuilt while a file it lists has a whole-second time without a whole second between it and the start of the build that read it; an older one is trusted. A modification time later than that start (a future date) never settles, so the change time alone decides for such a file. The on-disk producer cache a rebuild may read is validated as `rigor check` validates it, so what #1586 leaves stale there is stale for the command too.

A call that raises or ends in exit `70` MUST leave no world held. A target the command refuses as written (no such file, a position outside it) keeps it.

No typed file is kept between calls: `rigor_references` types the files with an open call of the name again on every call, as far as the ledger's tier 2 reads them. *Implementation:* what is kept beside the world is syntax read from one file at a time. The mixin scan of each corpus file (`LanguageServer::MixinScans`) is found again by the file's content and the target Ruby, and every call reads the content. What go to definition reads of a file (`CorpusCache`) is found by its path and served while its size, times and inode are unmoved, except where the tuple cannot be trusted (a whole-second modification time, `cache.validation: digest`); the content decides then.

A plugin that reads a project file without its `IoBoundary`, or lists one without a `watch:` or boundary listing row, is outside what these checks see, as it is for the language server.

### Arguments

- Every property MUST map to an accepted flag or operand (`spec/rigor/cli/catalogue_spec.rb`, [#2511](https://github.com/rigortype/rigor/issues/2511)); `enum` values (`rigor_sig_gen.params`) MUST match accepted flag values ([#2553](https://github.com/rigortype/rigor/issues/2553)).
- `inputSchema.required` MUST match server-enforced requirements ([#3412](https://github.com/rigortype/rigor/issues/3412)): `-32602` for `rigor_type_of` missing `file`/`line`/`col`, `rigor_lens` without non-empty string array `files`, `rigor_definition` / `rigor_references` without a string `target`, `rigor_symbols` without a string `query` (an empty string is a string, and is the command's usage error), or `rigor_annotate` missing `file`.
- Non-null non-object `arguments` → `-32602`; absent/`null` → `{}`.

### Configuration

Selected by first match ([ADR-33](../adr/33-mcp-server.md) WD7):
1. Call's `config` argument (non-blank string; blank/`null`/`false` fall through; other non-strings pass as `--config=<to_s>` and fail as CLI usage errors, [#3413](https://github.com/rigortype/rigor/issues/3413)).
2. Session default `rigor mcp --config=PATH`.
3. Auto-discovery (`.rigor.yml` / `.rigor.dist.yml` from server cwd).

Relative paths resolve against server cwd. Under `rigor mcp`, every config file (explicit, default, discovered, `includes:`), `baseline:`, and `signature_paths:` file MUST be a regular file (so `/dev/stdin` or FIFOs cannot block or read the JSON-RPC stream), else `isError: true` with `config path is not a regular file: …` / `baseline path is not a regular file: …` / `signature path is not a regular file: …` ([#3472](https://github.com/rigortype/rigor/issues/3472)). Source discovery and required-features scans skip non-regular files; CLI outside `rigor mcp` keeps reading pipes/devices ([#3432](https://github.com/rigortype/rigor/issues/3432)).

## Tool results

Valid `tools/call` requests MUST return `{"content": [<text block>, ...], "isError": <boolean>}` (never a JSON-RPC error):

- `content[0]`: command's whole stdout if non-empty, else whole stderr.
- `isError`: `true` iff exit status is `64`, `70`, or non-zero with empty stdout (e.g. `rigor check` exit `1` with JSON on stdout is `false`).
- Uncaught exceptions keep the server up and return `isError: true` (`SystemExit` reports status; `StandardError` logs backtrace to stderr).

### Additional content blocks

Zero or more conditional `text` blocks after `content[0]`, in order:

1. **Configuration warnings** (#2231): `{"config_warnings": [...]}` for `config`-taking tools when [config-audit warnings](config.md#the-three-validation-tiers) exist, unless `content[0]` already has `config_warnings` (`rigor_check`) or config failed to load.
2. **Shape notice** ([ADR-126](../adr/126-cli-grammar-and-catalogue.md) WD4): for `rigor_type_of` / `rigor_explain` when stdout is non-empty and stderr carries the transitional top-level JSON shape change notice.
3. **Coverage stderr** ([#2206](https://github.com/rigortype/rigor/issues/2206)): for `rigor_coverage` when stdout is non-empty and stderr is non-blank (surfaces skipped paths).

Clients MUST tolerate unrecognized trailing `text` blocks; only `content[0]`'s position is fixed.

## Gates

- `spec/rigor/mcp/server_spec.rb`, `spec/rigor/mcp/loop_spec.rb`: argv pinning (`rigor_check`, `rigor_type_of`, `rigor_triage`, `rigor_sig_gen`), `--` before operands, and that `server/discover` / § Skills load no `rigor/cli`.
- `spec/rigor/cli/catalogue_spec.rb`: ties tools and properties to the command catalogue (ADR-126 WD3, #2511).
- `spec/rigor/mcp/server_navigation_spec.rb`: each navigation tool's document equals its CLI command's for the same arguments.
- `spec/rigor/mcp/server_held_world_spec.rb`: § "The held world": reuse, each kind of edit, the key, failure, and the other tools.
- `spec/rigor/mcp/skill_catalog_spec.rb`: validates `skills/` digests/sizes, stringified front matter, gemspec parity, internal relative links, and client limits (100 skills/server, 100,000 bytes/file, 400,000 bytes/skill).
