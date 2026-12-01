# Language Server — in-process Ruby LSP for Rigor

**Status:** Draft. Supersedes only when a future ADR is opened against
the contract.

[ADR-0](../adr/0-concept.md) deferred LSP integration so the CLI-first
inference engine could mature. Editor mode v1
([`docs/design/20260516-editor-mode.md`](20260516-editor-mode.md)) is
the CLI-shell-out floor and works today. This doc designs the
**in-process Ruby Language Server** that turns that floor into a
"keystroke-fast" feedback loop without re-spending Ruby VM / RBS
env startup on every keystroke.

The framing decisions, language comparison, and architecture-three-way
discussion are not repeated here; see the chat thread that produced
this doc. This file binds the decisions.

## Decisions

- **Architecture: B (in-process Ruby LSP).** One LSP process hosts
  `Rigor::Analysis::Runner`, plugins, `Environment`, the RBS load,
  and a Ractor pool. Per-request work is per-buffer inference only.
- **Language: Ruby.** Same runtime as the analyzer. No IPC, no
  shell-out, no cross-language type marshalling.
- **Library: `language_server-protocol` gem (thin).** Provides
  JSON-RPC framing + the LSP type set. Solargraph / RuboCop LSP /
  Steep all use it. Rigor owns its own dispatcher, lifecycle, and
  message routing rather than living inside `ruby-lsp`'s addon
  framework (which assumes a Shopify-style lifecycle Rigor doesn't
  fit).
- **CLI surface: `rigor lsp` subcommand.** Same gem, same binary,
  same configuration discovery as `rigor check` / `rigor type-of`.
  No separate gem to publish today; the v1 LSP is part of the
  rigor gem itself. The packaging shape (bundled vs.
  standalone `rigor-lsp` gem vs. `ruby-lsp-rigor` addon) is
  decided in [`ADR-19`](../adr/19-language-server-packaging.md)
  along with the trigger conditions that would re-open the
  question.
- **Transport: stdio JSON-RPC.** No TCP / IPC / Unix socket in v1.

## Why architecture B beats A and C for Rigor

The bottleneck is not LSP protocol overhead. It's Ruby VM startup
(~150ms) plus `Environment.for_project` (~100-300ms warm,
1000ms+ cold) plus plugin loading. Editor mode v1's CLI shell-out
pays that cost on every keystroke; in-process pays it once and
amortizes across the session.

| | A (CLI shell-out) | B (in-process Ruby) | C (polyglot + Ruby daemon) |
|---|---|---|---|
| Wall clock per request | 500ms–1.5s | 30–200ms | 50–250ms |
| Analyzer interop | subprocess args | direct require | JSON-RPC / msgpack |
| Plugin facts shared across requests | no | **yes** | requires daemon API |
| Ractor pool reuse | impossible (one-shot) | **yes** | yes, daemon-side |
| Codebase footprint | 0 (editor mode v1) | LSP server | LSP shell + daemon + IPC schema |
| Distribution | single gem | single gem | single static binary + gem |

Architecture C wins on protocol-side perf and binary distribution
but loses on every other axis Rigor cares about today. If LSP
protocol latency ever becomes the bottleneck (no signal it will),
revisit C with Go or Rust as the protocol shell.

## CLI surface

```sh
rigor lsp [--transport=stdio] [--log=PATH] [--config=PATH]
```

- `--transport=stdio` (default; only value accepted in v1). TCP /
  Unix socket transports are queued behind concrete demand.
- `--log=PATH` writes LSP wire log + server-side debug output. When
  unset, server-side logs go to `stderr` (clients route via
  `window/logMessage`).
- `--config=PATH` mirrors `rigor check --config=PATH`. The LSP
  uses `Configuration.discover` (the same code path) when unset.

No positional arguments. The LSP server has no "paths" — the
client tells it what's open via `textDocument/didOpen`.

## Request → internal API mapping

| LSP method | Direction | Rigor internal | Notes |
|---|---|---|---|
| `initialize` | C→S | bootstrap `Environment.for_project` + plugin `#prepare` + pre-passes | Returns advertised capabilities. Project root from `rootUri` / `workspaceFolders`. |
| `initialized` | C→S | no-op | Triggers optional `workspace/didChangeWatchedFiles` registration. |
| `shutdown` | C→S | release runner, drain workers | Server stays alive until `exit`. |
| `exit` | C→S | `exit 0` | Terminates the process. |
| `textDocument/didOpen` | C→S | virtual file table `{uri => bytes}` | Triggers diagnostic publish. |
| `textDocument/didChange` | C→S | mutate virtual table | Triggers debounced diagnostic publish. |
| `textDocument/didSave` | C→S | no-op in v1 | Diagnostics already fresh from `didChange`. |
| `textDocument/didClose` | C→S | drop entry from virtual table | Publish empty diagnostics for the URI to clear inline markers. |
| `textDocument/publishDiagnostics` | S→C | `Runner.run(buffer:)` → `Result#diagnostics` → LSP `Diagnostic[]` | Per-file emission; one notification per dirty file. |
| `textDocument/hover` | C↔S | `Scope#type_of` at position (`Source::NodeLocator` + `ScopeIndexer`) — the existing `rigor type-of` core | Returns markdown body. |
| `textDocument/definition` | C↔S | (deferred) `Reflection` symbol index | Slice 7+. |
| `textDocument/documentSymbol` | C↔S | walk Prism AST collecting `ClassNode`/`ModuleNode`/`DefNode` → LSP `DocumentSymbol[]` | |
| `workspace/didChangeConfiguration` | C→S | `Configuration.discover` reload + Environment rebuild | Drops cached pre-passes. |
| `workspace/didChangeWatchedFiles` | C→S | per-file cache invalidation | See § "Project context refresh". |

Everything else is unadvertised in `ServerCapabilities`; clients
that ask receive `MethodNotFound`. Out-of-scope methods are
enumerated in § "Out of scope for v1".

## Buffer state model

The LSP server maintains a per-session `BufferTable` keyed by
`DocumentUri`:

```ruby
class BufferTable
  # uri -> { bytes: String, version: Integer, dirty: Boolean }
end
```

- `didOpen` populates an entry.
- `didChange` mutates `bytes` + bumps `version`. `dirty: true` until
  diagnostic publish completes.
- `didClose` deletes the entry. Diagnostics for the URI are
  cleared with an empty publish.

When a diagnostic run fires, the server materializes one
`BufferBinding` per dirty entry:

```ruby
BufferBinding.new(
  logical_path: uri_to_project_path(uri),
  physical_path: write_tempfile(bytes)
)
```

Path mapping (`uri_to_project_path`) normalises `file://...` to
the project-root-relative path the runner expects. On Windows the
URI decode is responsible for drive-letter folding; v1 spec for
that case lives in § "Open questions".

Why temp files instead of an in-memory `{path => bytes}` parser
override? `Runner` / `WorkerSession` / pre-pass scanners already
parse from physical paths through `BufferBinding.resolve`. Routing
the LSP buffer through a temp file reuses that contract bit-for-bit
— no new parser entry point, no second code path to maintain. The
temp file lives under `Dir.tmpdir` and is unlinked when the buffer
entry is dropped.

## Concurrency

**Superseded (issue #142, landed):** this section originally specified
a Ractor pool booted once at `initialize` and reused across every
request. That shape does not fit what actually landed, for two
reasons discovered while implementing it, and the text below
describes the real mechanism instead of silently drifting from what
ships.

1. The active pool backend everywhere else in Rigor is **fork**, not
   Ractor (ADR-15 Amendment; the Ractor pool is preserved only behind
   `RIGOR_POOL_BACKEND=ractor` — see § "Library choice" and
   `Rigor::Analysis::Runner::PoolCoordinator`). The LSP pool follows
   suit rather than being the one caller left on the abandoned
   backend.
2. `Rigor::Analysis::Runner` and `Rigor::LanguageServer::ProjectContext`
   already gave `DiagnosticPublisher#run_analysis` a **persistent,
   shared `Environment` + `ProjectScan`** before #142 (slice 7): every
   single-buffer publish already reuses one warm `Environment.for_project`
   build and one warm plugin-`#prepare` pass, never rebuilding either
   per request. There was no separate "pool warm-up" cost left to hide
   behind an `initialize`-time boot — the expensive part was already
   amortized. What #142 needed was purely a **dispatch-side** change:
   run several buffers' analyses in parallel instead of one at a time.

The mechanism that landed:

- `Rigor::Analysis::Runner::BufferPoolDispatcher` (a sibling of
  `PoolCoordinator`, not a Ractor pool object) runs one independent
  `Runner#run` per dirty buffer, `fork`ing N children that
  copy-on-write inherit the PARENT process's already-warm `Environment`
  + `ProjectScan` — so a batch pays **zero** extra RBS-env-build or
  plugin-`#prepare` cost over today's sequential path; only the
  per-file inference itself moves off the main process. There is no
  live pool sitting idle between publishes: each batch forks fresh
  child processes and they exit when done, which is the right shape
  for a bursty, debounced workload (steady stream of single-buffer
  publishes, occasional bursts) rather than a saturated one.
- `Rigor::LanguageServer::PublishBatcher` coalesces `publish_for`
  calls whose per-URI debounce timers elapse close together (a
  workspace-wide rename, a git branch switch touching many open
  files) into ONE `#publish_many` round dispatched through
  `BufferPoolDispatcher`, single-flighted the same way the #246 save
  round already is. A lone edit still takes exactly today's
  single-buffer path (`#run_and_notify`) — the batch layer is a
  no-op for N=1.
- **Size gate, added on review:** below `BufferPoolDispatcher::DEFAULT_MIN_BATCH_SIZE`
  (16; override via `RIGOR_LSP_POOL_MIN_BATCH`), `#analyze` takes the
  sequential in-process path even when the pool is otherwise
  available. A measurement against this repo's own `lib/rigor`
  showed `fork` + `Marshal` + `Process.waitpid2` overhead exceeding
  the parallelism win below roughly N=12 — squarely the size of a
  realistic burst — and only paying off cleanly from N=16 up; see
  `BufferPoolDispatcher`'s own doc comment for the full table. The
  gate's fallback is the exact same computation the sequential path
  already runs, so it is never slower than today, only slower than
  the pool it declines to use below the threshold.
- Pool size N resolves from `parallel.workers:` / `RIGOR_RACTOR_WORKERS`,
  mirroring `rigor check`, exactly as originally specified.
- `hover` / `documentSymbol` still run inline on the main process
  (cheap; no per-buffer inference) — unchanged from the original text.
- `$/cancelRequest` is **not** wired to the buffer pool. It was never
  implemented for the single-buffer path either (the "Out of scope
  for v1" list already queues cancellation finer than per-request);
  the sentence about a per-request cancel flag above described an
  aspiration this landing did not need to satisfy and was removed
  rather than left to imply otherwise.
- Buffer substitution is per-JOB, not per-session: each dirty buffer
  carries its OWN `BufferBinding` (logical path → its own editor
  tempfile) all the way into its fork child, so a worker never reads
  the file as it sits on disk nor a sibling buffer's bytes even when
  several are dispatched together — the risk `PoolCoordinator`'s
  existing single-session `@buffer` slot does not generalize to
  (editor mode there forces sequential specifically because it has
  only one buffer binding per run).

Editor mode v1 still forces `workers: 0` for the CLI's one-shot
`--tmp-file` path, where pool warm-up genuinely would dominate a
single invocation — that trade-off is unchanged. The LSP differs
because the process itself is long-lived and the warm state
(`Environment` + `ProjectScan`) is already shared across requests
independent of this issue, so a batch dispatch has nothing left to
amortize except the inference work itself.

## Project context refresh

The project-wide pre-passes (`SyntheticMethodScanner`,
`ProjectPatchedScanner`, plugin `#prepare`, dependency-source
walker) are expensive (~hundreds of ms to seconds depending on
project size). They MUST NOT re-run on every keystroke.

The session holds a **context generation counter** + a derived
snapshot:

```ruby
class ProjectContext
  attr_reader :generation, :synthetic_method_index,
              :project_patched_methods, :plugin_registry,
              :environment
end
```

Invalidation rules:

| Event | Action |
|---|---|
| `workspace/didChangeWatchedFiles` for a project `.rb` file | invalidate the per-file synthetic-method / project-patched contribution; rebuild affected index slice |
| `workspace/didChangeWatchedFiles` for `.rigor.yml` / `Gemfile.lock` | bump generation; rebuild whole context |
| `workspace/didChangeConfiguration` | bump generation; rebuild |
| `didChange` for an open buffer | NO invalidation — buffer is virtual, not on disk; pre-passes already see virtual bytes via `BufferBinding` |

Buffer pre-passes always rerun against the virtual file table when
publishing diagnostics — they're cheap enough at single-file scope.
Project-wide rerun is gated behind `workspace/didChangeWatchedFiles`.

If the client doesn't support `workspace/didChangeWatchedFiles`
(e.g. minimal clients), the LSP falls back to "rebuild context on
every Nth request" with N=20 as a safety hatch. Coarse but
correct.

## Diagnostic streaming

LSP requires server-pushed `textDocument/publishDiagnostics`. The
server publishes:

- On `didOpen` — fresh diagnostics for the opened buffer.
- On `didChange` — debounced 200ms after the LAST keystroke.
  Each new `didChange` resets the timer. Prevents publish storms
  during fast typing.
- On `didClose` — empty diagnostic array for the URI (clears
  inline markers).

Per-buffer analysis scope on `didChange`: only the changed buffer
gets a fresh publish. The whole-project promotion is decided below.

### Whole-project publishes on save (decided 2026-08-01)

Editor mode option B shipped for the CLI in #146, so the LSP can
promote. Seven decisions fix the shape; "publish set" is the URIs one
publish round targets, distinct from the analysis scope that produced
the diagnostics (see `CONTEXT.md`, where **scope** is a trapped term).

1. **Publish set = open buffers only.** Never a URI the client has not
   opened. The clearing obligation then has a defined end (`didClose`),
   where a set of unopened URIs the server published to would be owned
   forever. It also keeps the server inside push-diagnostics semantics
   instead of implying workspace diagnostics.
2. **Every round publishes to the whole publish set**, not only the
   affected files. One recheck already yields whole-project
   diagnostics, so partitioning them by open URI is free — and a stale
   marker becomes impossible by construction rather than by a
   "what did I publish last time" ledger. Same reasoning as #204's
   table diff.
3. **A dirty buffer is excluded from the publish set except as itself.**
   Only one buffer's bytes are ever bound, so publishing another dirty
   buffer's diagnostics would report on its stale on-disk bytes — worse
   than silence. Invariant: *each URI's markers come from the last
   analysis that saw that URI's current bytes* — a dirty buffer's own
   `didChange` publish, a clean buffer's latest save round. Since
   ADR-124 a buffer's markers also read other files' declarations, so
   a save round ends by re-publishing each dirty buffer from its own
   bytes, and a watched-file or configuration change re-publishes every
   open buffer.
4. **The trigger is `didSave`, not `didChange`.** Phase attribution of
   one CLI option-B invocation (mastodon `app/models`, 248 files, warm,
   4-file closure) puts per-file analysis + merge at ~0.60s; boot,
   RBS env and the pre-pass — the other ~0.73s — are already warm or
   prebuilt in the LSP. That is 2-3x the `didChange` → publish p50
   target below, on a project a fifth the size of the target profile.
   Save is also where the user's mental model puts "the rest of the
   project catches up". Consequence: the round reads bytes that are on
   disk, so it needs **no `BufferBinding` at all**.
5. **State is an in-process `IncrementalSession` on `ProjectContext`,
   seeded from the on-disk snapshot when one exists, never written
   back.** Not writing follows the existing `cache_store` decision
   (read-only, so concurrent sessions never race on shared state); a
   long-lived process gains little from persisting what it already
   holds in memory. Seeding is one-directional: a terminal
   `rigor check --incremental` warms the LSP, not the reverse.
6. **The first round builds the baseline when no snapshot seeds it**,
   on the existing `Debouncer` under one project-wide key. Nothing
   blocks: the saved buffer was already published by its `didChange`,
   and the other tabs update when the round lands. A round captures
   `ProjectContext#generation` at entry and **discards its result if the
   generation moved** — otherwise an invalidated world's diagnostics
   get published.
7. **Single-flight, no size cap.** The Debouncer cancels only tasks
   that have not started, so two rounds can otherwise run concurrently
   over one session's mutable state; a mutex plus a "re-run pending"
   flag keeps exactly one round touching it and collapses a burst of
   saves into at most one extra round. No cap on closure size:
   re-analysing everything after an edit to a base class everything
   includes is the work correctness requires, and a cap would make
   whether other tabs update depend on dependency topology in a way
   the user cannot observe — slowness is visible, silent staleness is
   not.

What this deliberately does not give: the effect of an **unsaved** edit
on other files. That is the CLI's option B (which does bind a buffer);
the LSP trades it for the p50 budget.

Severity profile + per-rule overrides apply as in `rigor check`.
LSP `DiagnosticSeverity` mapping:

| Rigor `Diagnostic#severity` | LSP `DiagnosticSeverity` |
|---|---|
| `:error` | `Error` (1) |
| `:warning` | `Warning` (2) |
| `:info` | `Information` (3) |
| `:hint` | `Hint` (4) |

`source` field on LSP `Diagnostic` is `"rigor"`. `code` is the
rule identifier (`"call.undefined-method"`, `"flow.always-raises"`,
…). `data` carries the plugin source family (`:builtin` /
`"plugin.activerecord"` / …) so client-side filters can be wired
later.

## Capabilities advertised in v1

```ruby
{
  textDocumentSync: {
    openClose: true,
    change: TextDocumentSyncKind::FULL  # now INCREMENTAL — see below
  },
  // NOTE: not advertised by the implementation — `diagnosticProvider`
  // belongs to the PULL model (`textDocument/diagnostic`), which this
  // server does not implement. Push `publishDiagnostics` needs no
  // capability, which is why the save-round promotion above changes
  // nothing here.
  hoverProvider: true,
  documentSymbolProvider: true,
  positionEncoding: "utf-16"             # LSP default; UTF-8 queued
}
```

`change: FULL` shipped first because incremental change handling
requires line/column tracking against UTF-16 code units — non-trivial
correctness work. `FULL` resends the whole buffer on every keystroke;
network is local stdio so the bandwidth is irrelevant, and the cost
is in the runner, not in transport.

**Superseded**: the server now advertises
`TextDocumentSyncKind::INCREMENTAL`, and `Rigor::LanguageServer::IncrementalSync`
applies each `contentChanges` range edit to the held buffer in UTF-16
code-unit space. The full-text entry form (a change with no `range`)
stays legal and is still handled. A change that cannot be applied
confidently leaves the buffer untouched and marks the URI
desynchronised — diagnostics are cleared and providers decline until a
full-text change or a re-open re-establishes it.

## Library choice

`language_server-protocol` (mtsmfm) ships:

- JSON-RPC framing over `stdio` / `socket`.
- The full LSP type set as Ruby Data-shaped value classes.
- A minimal `LanguageServer::Protocol::Transport::Stdio` reader/writer.

What it does NOT ship:

- A server lifecycle. We own `LanguageServer::Server` (state
  machine: uninitialized → initialized → shutdown → exit).
- A request dispatcher. We own a method-symbol → handler hash.
- A worker pool. We bind directly to Rigor's Ractor pool.

`ruby-lsp` (Shopify) ships all three but assumes a specific addon
lifecycle and an opinionated "extensions register here" surface
that's redundant for a single-tool LSP. Rigor doesn't need the
multi-extension scaffolding; we want the minimal protocol layer
with full control of the lifecycle. Hence the thin choice.

## Slicing

Each slice ships its own commit with specs. Same discipline as
editor mode v1's seven-slice cut.

1. **`rigor lsp` CLI subcommand stub.** Accepts `--transport=stdio`,
   prints capabilities skeleton, exits on `shutdown`+`exit`. No
   real analysis yet. Spec: dispatch a minimal `initialize` →
   `shutdown` → `exit` sequence through `LanguageServer::Server`
   and assert the response shape.
2. **`Rigor::LanguageServer::Server` lifecycle.** State machine,
   JSON-RPC dispatcher over stdio, capability negotiation.
   Re-uses `language_server-protocol` for framing.
3. **`BufferTable` + `didOpen` / `didChange` / `didClose`.**
   Maintains the virtual file table. No diagnostics yet.
4. **`publishDiagnostics` on `didChange` (debounced 200ms).**
   Materialise `BufferBinding`, run `Runner` with buffer mode,
   convert `Diagnostic`s to LSP shape, push. End-to-end the first
   user-visible payoff.
5. **`textDocument/hover`.** Wraps `rigor type-of`'s core (Scope
   index + `NodeLocator` + `Scope#type_of`). Returns a markdown
   hover body with type + RBS-erased form.
6. **`textDocument/documentSymbol`.** Walks Prism AST collecting
   `ClassNode` / `ModuleNode` / `DefNode` → LSP `DocumentSymbol[]`.
7. **`workspace/didChangeWatchedFiles` + ProjectContext invalidation.**
   File-system events drop the affected index slice; pre-passes
   rebuild incrementally.
8. **Worker-pool dispatch for multi-buffer publishes (landed, issue
   #142 — as fork, not Ractor; see the "Concurrency" section's
   "Superseded" note for why).** A burst of buffers whose debounce
   timers elapse together publishes through ONE
   `Rigor::Analysis::Runner::BufferPoolDispatcher` round instead of N
   sequential `Runner` calls. `hover` / `documentSymbol` stay
   main-process, as originally specified.
9. **(deferred) `textDocument/definition`** — needs a
   `Reflection`-side symbol index keyed on FILE:LINE.
10. **Incremental `didChange`** (landed) — UTF-16 offset
    bookkeeping + line/column conversion, in
    `Rigor::LanguageServer::IncrementalSync`.

After slice 8 the v1 LSP is feature-complete for the
"keystroke-fast linting + hover-type" loop that the editor mode
v1 already targets but at 10× the responsiveness.

## Out of scope for v1

- `textDocument/completion` (substantial — needs a separate
  completion-engine design; not blocked by anything in this doc).
- `textDocument/codeAction` (refactorings — different problem).
- `textDocument/formatting` (RuboCop's job).
- `textDocument/rename` (needs a project-wide symbol index).
- `textDocument/semanticTokens` (cosmetic, optional).
- `textDocument/inlayHint` (cosmetic, optional).
- Multi-root workspaces (single-root only in v1).
- TCP / socket transports.
- Incremental sync (was queued as slice 10; landed since).
- Cancellation finer than per-request (queued).

## Open questions

- **Windows path encoding.** LSP URIs decode `file:///C:/foo/bar.rb`
  on Windows; the project-relative path mapping needs to handle the
  drive-letter case + path-separator folding. v1 documents the
  expected shape but Windows CI for the LSP isn't planned for v1.
- **Logging policy.** Server-side log writes split: protocol log
  (LSP `window/logMessage` events sent to the client) vs operational
  log (file written under `--log=PATH`). Recommend mirror to both
  when `--log` is set; otherwise file-log goes to `stderr` and
  client sees only `:error`-level events via `showMessage`.
- **Configuration reload.** `workspace/didChangeConfiguration`
  payload format is client-specific. v1 ignores the payload and
  re-runs `Configuration.discover`. A `--workspace-config-format`
  flag may surface later if specific clients (Neovim's lspconfig,
  VSCode's Rigor extension) want bespoke shapes. Since #2726 the
  payload's `rigor` section carries editor-presentation settings
  ([`internal-spec/language-server.md`](../internal-spec/language-server.md));
  the reload itself is unchanged.
- **Hover content format.** LSP `Hover#contents` accepts
  `MarkupContent { kind, value }`. v1 ships `kind: "markdown"` with
  ```` ```ruby ```` code blocks for type + RBS-erased lines. Plain
  text fallback for clients that only support
  `MarkupKind::PlainText` is queued.
- **`initializationOptions` shape.** v1 reads `config_path:` and
  `cache_path:` if present, both optional. The exact JSON-Schema
  for this is finalized when slice 1 lands. Since #2726 it carries the
  editor settings' `rigor` section
  ([`internal-spec/language-server.md`](../internal-spec/language-server.md)).
- ~~**Single-buffer vs project-scope diagnostics.**~~ Resolved
  2026-08-01 — see § "Whole-project publishes on save".

## Performance targets

These are aspirational steady-state targets after slice 8 against a
warm session on a current laptop (8-core, 32GB), 5K-file project:

| Operation | Target wall clock | Path |
|---|---|---|
| Cold start (`initialize` → first publish) | < 3s | Environment build + pre-passes |
| `didChange` → `publishDiagnostics` | < 250ms (p50), < 500ms (p95) | Debounce + single-file inference |
| `hover` | < 100ms (p95) | Scope index + type_of |
| `documentSymbol` | < 50ms (p95) | Prism walk |
| Memory steady-state | < 600 MB | RBS env + Ractor pool + N buffers |

The cold-start budget is dominated by RBS env build; cache-hit warm
start should be < 1.5s. The `didChange` budget assumes single-file
scope (option A). Option B (project scope + per-file diagnostic
cache) would tighten p95 substantially once available.
