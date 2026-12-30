# `rigor lsp`: the language server

Status: **Draft, binding on the implementation.** Normative contracts of `rigor lsp`: positions (#2795), request order and cancellation (#3493), request scope (#3493), position-index cache (#3493), effects in the editor (#3665), editor settings (#2726), inlay hints (#2727), code actions (#2728), definition (#143), references (#3567), and rename (#2730). Related docs: [`docs/design/20260517-language-server.md`](../design/20260517-language-server.md), [ADR-19](../adr/19-language-server-packaging.md), and [manual ch. 9](../manual/09-editor-integration.md). Changes to this behaviour MUST update this page in the same pull request.

Keywords MUST, MUST NOT, SHOULD, and MAY follow [RFC 2119](https://www.rfc-editor.org/rfc/rfc2119). "The server" means a `rigor lsp` process.

## Positions

The server declares `positionEncoding: "utf-16"`. Every `character` sent (diagnostics, hover ranges, document symbols, selection ranges, inlay hints, text edits) and read MUST count UTF-16 code units. Rigor's internal columns remain byte columns; the server converts at the boundary via `LineIndex`:

- **Source text:** A position MUST be converted against the text its column was computed from (published diagnostics against analysis bytes, never a later buffer edit). Client-sent buffers are always UTF-8 regardless of magic comment. Whole-project disk reads convert against disk bytes decoded as the file's magic comment declares (`Shift_JIS` read as `cp932`) only when that decoding matches the client's lines at the same UTF-16 lengths (line endings aside), and as UTF-8 otherwise. A leading UTF-8 BOM on disk (counted by Prism on line 1) counts zero units.
- **Line endings:** A line ends at `\n`, as Prism counts lines; a preceding `\r` is not part of the line.
- **Clamping and invalid bytes:** Columns past line end MUST clamp to line end; columns inside a character round down to character start; neither raises. A maximal subpart of bytes invalid in the text's encoding counts one unit (matching `String#scrub`).
- **Diagnostics:** A diagnostic is a point range (`start == end`).

`rigor check` prints byte columns. The VS Code extension's check task converts them on completion using the same rules (taking open documents' text as the client's); a contributed problem matcher cannot convert.

## Request order and cancellation

The server handles messages sequentially in read order, reading ahead while a request runs to inspect queued messages (#3493):

- **Responses:** Every request MUST receive exactly one response; notifications (`didOpen`, `didChange`, `didSave`, `didClose`, `workspace/didChangeConfiguration`, …) receive none and MUST run in read order without dropping or reordering.
- **Cancellation:** A `$/cancelRequest` for a queued request MUST prevent it from running and answer `RequestCancelled` (`-32800`) when reached. Cancelling a running, answered, or unknown request is a no-op; `initialize` and `shutdown` are never cancelled. `$/cancelRequest` is consumed only as a notification whose `params` is an object with an Integer or String `id`; otherwise it is handled normally (if sent with an `id`, answered `MethodNotFound` `-32601`).
- **Stale position requests:** A position request (`hover`, `inlayHint`, `codeAction`, `signatureHelp`, `completion`, `documentSymbol`, `selectionRange`, `definition`, `prepareRename`, `rename`) with a queued `didChange` for its document behind it MUST NOT run; answer `ContentModified` (`-32801`), then apply the `didChange`.
- **Stale project requests:** `references` reads every file spelling the name, so a queued `didChange` for *any* document behind it answers `ContentModified` (`-32801`) ([ADR-136](../adr/136-references-and-rename.md) WD7). `prepareRename` and `rename` keep the single-document rule while renaming locals only.
- **Lifecycle and validation:** Both answers apply once initialized; pre-`initialize` and post-`shutdown` state errors still apply. A request or `didChange` with non-object `params.textDocument` follows § "Malformed input".

*Implementation:* `Rigor::LanguageServer::Loop`. *Pinned:* `spec/rigor/language_server/loop_spec.rb` § "queued requests".

## Malformed input

A malformed message MUST NOT end the session (#3521). Each case is answered or dropped with a STDERR log line, and reading continues:

- **Framing:** Header lines end in `\r\n` or `\n`. Only a whole line matching `Content-Length` (case-insensitive; last wins) counts. Bodies are read in chunks so memory tracks arriving bytes rather than claimed length. Missing `Content-Length` answers `ParseError` (`-32700`, `id: null`); unframed bytes or short-body remainders prefix the next header block, which resynchronises at its last `Content-Length:`. A body longer than `Content-Length` consumes the next header, losing that frame.

| Condition | Response / Behaviour |
| --- | --- |
| Framed body is invalid JSON | `ParseError` (`-32700`), `id: null` (in read order). |
| Valid JSON, non-object (array/scalar) | `InvalidRequest` (`-32600`), `id: null`. |
| Object without `method` and without `result`/`error`, or object/array `id` | `InvalidRequest` (`-32600`), `id` if Integer/String else `null`. |
| Response (`result` or `error` without `method`) | Never answered, whatever its `id`. |
| Missing/non-object `params` or required member (`textDocument`, `position`, `uri`, …) | Request: `InvalidParams` (`-32602`). Notification: logged and dropped. |
| Unappliable `didChange` once `textDocument.uri` is known (missing/non-array/unreadable `contentChanges`, missing `textDocument.version`, or apply exception) | Keep held text, mark document desynchronised (like an unappliable range edit), publish empty diagnostics. Only full-text change or re-open clears the mark; range edits keep it. |
| Any other `StandardError` in handler/provider (e.g. String `context` or server defect) | Request: `InternalError` (`-32603`). Notification: dropped. Log method + top of backtrace. |

- **Boundary & exit:** Member checks stop at object structure (non-String `uri` or non-Integer `line` passes to the provider, which answers or raises `InternalError`). Non-`StandardError` exceptions (signals, `exit`) and response write failures still end the process. EOF inside a header or body logs without a stack trace and exits (`0` if `exit` was never sent). Reader exceptions raise after preceding messages are handled.

*Implementation:* `Rigor::LanguageServer::FrameReader`, `Loop` (`#reject`, `#dispatch`), `Server#param`. *Pinned:* `spec/rigor/language_server/frame_reader_spec.rb`, `spec/rigor/language_server/loop_spec.rb` § "malformed input".

## The request scope

Requests that type (`hover`, `inlayHint`, `codeAction`, `signatureHelp`, `completion`, `definition`, `references`) run inside a request scope (#3493):

- **Single-parse:** Every file named by a discovery handle MUST be parsed at most once per request.
- **Lifetime:** Opened at dispatch, closed on return or raise, releasing all thread-local run-scoped digest, stat, and resolver memos. Only § "The position-index cache" and `WorldWatch` stat records (revalidated against current stat) survive across requests; no parse is reused across buffer versions.
- **Equivalence:** Answers MUST match `rigor check`, differing only where the resolver rehydrates a `def`'s `Module.nesting` in compact `class Outer::Flat` (no longer reading `Outer`'s constants).
- **Validation & withholding:** Carries `cache.validation` (`digest` re-hashes every freshness check). Withheld requests (`RequestCancelled`, `ContentModified`) open no scope.

*Implementation:* `Rigor::LanguageServer::RequestScope` (via `Server#dispatch`). *Pinned:* `spec/rigor/language_server/request_scope_spec.rb`.

## The position-index cache

The server caches per open document its current buffer parse (`parse_for(path, entry)`) and typed scope index (`with_scope_index(path, entry)`) ([ADR-134](../adr/134-read-ledger.md) WD7, tier 1):

- **Criterion & keying:** Cached answers MUST match uncached execution under [ADR-87](../adr/87-null-build-floor.md)'s stat premise. Slots are keyed by buffer entry identity (new entry per `didOpen`/`didChange`), never by URI, version, or generation.
- **World token (`ProjectContext#world_token`, `WorldToken`):** Compares `Environment` and project scan by identity, configuration content, `effects:` identity, `effects_mode` (§ "Effects in the editor"), and configured-file content digests in fold order. Plugin reads live in the slot's receipt, not the token. Consumers MUST compare tokens rather than assembling custom keys. Unsaved other buffers are not inputs ([ADR-124](../adr/124-editor-publish-cross-file-discovery.md) WD2) unless they move the required-feature set.
- **World revalidation:** Checked once per request scope (at first token read or `ProjectContext#fold_view_for`) without `workspace/didChangeWatchedFiles` (#3634): re-lists configured files and signature files (stat-validated) and validates `Plugin::IoBoundary` rows. Any change resets and rebuilds the world. Only built world parts are checked; reads outside `Plugin::IoBoundary` are uncovered.
- **Directory listings & freshness:** Agreed listings (configured paths, signature roots, plugin `**/` + 1 name pattern) store `(inode, mtime, ctime)` of traversed directories captured before listing; trusted only when both `mtime` and `ctime` lie >= 1 whole second before capture (#1586) and not under `cache.validation: digest`. Signature files, plugin-read files, and `:stat` rows are stat-checked every request; other plugin row patterns validate in full every request. Configured-file and signature digests use ADR-87 stat packs (settled -> `File::Stat`; moved/racy -> re-hash; `digest` mode -> always re-hash). Until #1586 is fixed, a whole-second mtime is not trusted, file by file: a configured, signature or plugin-read file is re-hashed, the go-to-definition per-file facts and the required-features scan read it again, and a `:stat` listing row that lists one without a whole second between its times and the project scan's build is stale (a modification time later than that build is judged by the change time alone).
- **Coarse receipt:** A moved token misses and rebuilds (no world diff). Receipts hold the earliest `Plugin::IoBoundary` row per file/comparator or listing from build and later reads; any stale row misses.
- **Scope, retention & threading:** Built/read only inside a request scope. Holds 1 slot per open document (current buffer only), dropped on close/change, capped at `PositionIndexCache::MAX_ENTRIES` (LRU). New tokens or world resets drop all indexes (parses stay). Single-threaded on the dispatch thread; background resets bump `WorldEpoch` and the dispatch thread applies them on next cache entry.
- **Epoch-gated world builds (#3731, #3730):** Lazy world fields (environment with required features/signature records, project scan, world key, configured-file listing/real paths/discovery bundles, required-feature scans, save-round incremental session; cache store dropped only by save-round reset) build once per `WorldEpoch`. Epoch bumps on reset and config/`effects:`/`effects_mode` change. Readers wait on in-flight current-epoch builds (unless forked/dead thread); stale-epoch builds install nothing. Co-produced fields install atomically; world key is captured first.
- **Fold & request usage:** Refreshed discovery bundles replace context bundles (the buffer's own file keeps its disk bundle). `PositionIndex#fold` carries the seeded fold (tables, bundles, compact-header renames) so cache readers do not re-fold:
  - `hover`, `inlayHint`, `completion`, `signatureHelp`: read index (sentinel-spliced `completion`/`signatureHelp` parses are typed uncached).
  - `definition`: reads parse; typed lane reads index (§ "The typed lane").
  - `documentSymbol`, `selectionRange`, `foldingRange`: read parse.
  - `rename`: parses bytes as binary without path; reads neither.

*Implementation:* `PositionIndexCache`, `WorldWatch`, `WorldToken`, `WorldWatch::Inputs`, `WorldWatch::TreeSurvey`, `WorldEpoch` (via `ProjectContext`). *Pinned:* `position_index_cache_spec.rb`, `world_revalidation_spec.rb`, `world_epoch_spec.rb`, `project_context_spec.rb` § "world builds racing a reset".

## Effects in the editor

The server analyses with `Configuration#for_editor`: effect collection is off unless `effects:` writes `lsp: true` ([ADR-103](../adr/103-effect-labels.md) WD16 item 4), including for save-round config reloads. `effects_written?` still answers for the project. `effects.lsp` is excluded from the effects cache identity and snapshot `config_digest`, but `Configuration#effects_mode` (whether the editor collects, and whether `for_editor` suppressed project collection) is included in the re-baseline key and `WorldToken`, so toggling `effects.lsp` or `effects: false` re-baselines. When suppressed, no `effect.*` diagnostic is emitted.

*Implementation:* `Rigor::Configuration#for_editor` (in `ProjectContext`). *Pinned:* `project_context_effects_spec.rb`, `project_context_spec.rb`, `position_index_cache_spec.rb`.

## Editor settings

Personal client presentation preferences (separate from shared `.rigor.yml`).

### Scope

Editor settings MUST affect only presentation, never analysis, diagnostics, cache keys, or analysis inputs.

### Where they come from

The server reads one section, `rigor`:

- From `initializationOptions` in `initialize` (honoured on first publish).
- From `settings` in `workspace/didChangeConfiguration`, replacing the whole section (omitted keys revert to defaults; clients like Eglot that push `{}` reset `initializationOptions`).

Payloads MAY be `{ "rigor": { ... } }` or `{ ... }`. `{}` / `{ "rigor": {} }` give defaults; `null` / `{ "rigor": null }` leave current settings unchanged. Pre-`initialize` notifications are rejected. Each valid `didChangeConfiguration` invalidates the project context and re-publishes all open documents.

### Accepted keys

| Key | Type | Default | Effect |
| --- | --- | --- | --- |
| `diagnostics.minimumSeverity` | `"error"`, `"warning"`, `"info"`, `"hint"` | `"hint"` | Omits diagnostics below this LSP severity; still publishes empty list when all are omitted so existing markers clear. |
| `inlayHints` | object (kind -> Boolean) | `{}` | Toggles each [inlay-hint kind](#inlay-hints); omitted kinds default on. Unknown kind names are kept without logging. |

There is no hover-verbosity key (hover has one form).

### What is not applied

Unknown keys or wrong-typed values MUST be ignored (keeping current values; non-object payload/section keeps all settings) and logged to STDERR (`rigor-lsp: ignoring ...`), never returning an error.

### Precedence over the project

Project `.rigor.yml` `lsp.inlay_hints` (`variable_types`, `block_parameter_types`, `return_types`, `parameter_names`; default `true`) can force a kind off (`false`), and editor settings cannot re-enable it; editor settings can disable what the project leaves on. Merged via `Rigor::LanguageServer::EditorSettings.effective` on every inlay-hint request using the last-loaded project config. The server retains unmerged editor settings so re-enabling a kind in `.rigor.yml` restores the editor's last setting. *Pinned:* `spec/rigor/language_server/server_spec.rb` § "inlay hints".

## Inlay hints

`textDocument/inlayHint` (#2727) shows inferred types and parameter names; withheld hints are never replaced by weaker ones.

- **Scope & errors:** Answers on the open buffer using hover's project context, returning only hints inside `range` (inclusive) with UTF-16 positions. Returns `[]` (not an error) if unopened, out of sync, unparseable, or all kinds are off.
- **Type labels:** Withheld for `Dynamic` (`untyped`), any type carrying `Dynamic`, `top`, or `bot`. Never hides `nil`. Unions with > 3 non-`nil` members truncate to the first 3 + `| …` (+ `| nil` if present). Labels > 100 chars truncate with `…`, keeping trailing `?`, `| nil`, or `| nil)` (moving `nil` last first if needed). Otherwise formatted as hover writes them.
- **Loops and blocks:**
  - Inside `while`, `until`, `for`, block, or lambda (any depth): withhold `variableTypes` and `blockParameterTypes` for value-precise types (literals incl. `nil`, bounded int/float ranges, or types carrying them). Class types still show; no wider type is substituted.
  - After `for` in the same local scope (`def`, `class`, `module`, file): withhold value-precise `variableTypes`; a `def` containing `for` withholds value-precise `returnTypes` (#3343).
  - Inside implicit-receiver `Kernel#loop` block (any depth): withhold all `variableTypes` and `blockParameterTypes`, class types included (#2925).
  - *Known limit:* a class type rebound to another class in a block can still be shown wrong (#1220).

| Kind | Where | Label | Withheld when |
| --- | --- | --- | --- |
| `variableTypes` | After local's name at first binding in scope (`def`, `class`, `module`, file) | `: T` (as hover / `rigor type-of`) | RHS is a literal (number, string, symbol, regexp, `true`/`false`/`nil`, array, hash, range, lambda), `X.new` on a constant, unary `+`/`-` or `.dup` copy of either, or chained assignment ending in one; or local is reassigned, op-assigned (`+=`, `\|\|=`), or bound by multiple assignment, `rescue => e`, `for`, or pattern. |
| `blockParameterTypes` | After block's required/optional parameter | `: T` (at block entry) | Numbered parameters and `it`. |
| `returnTypes` | After `def` parameter list (or name if none) | `-> T` (bare RBS erasure of `sig-gen` return, parenthesised union) | Declared by RBS on class/ancestor or rbs-inline (`#:` / `# @rbs`) above/on line; top-level `def`, `def` on non-`self`, or `initialize`. |
| `parameterNames` | Before positional argument | `name:` | < 2 positional args; splat or `...`; arg is local/call with same name; receiver is not one class with RBS decl (`Dynamic`/union); overloads disagree, name none, or bind to rest; `send`/`public_send`/`__send__`, `[]`/`[]=`/writer/operator. Keyword/block args never hinted. |

- **Defaults & refresh:** All kinds default on (#3493) and read from the position-index cache. When effective enabled kinds change after `didChangeConfiguration` or save-round `.rigor.yml` reload, the server sends `workspace/inlayHint/refresh` (#3493) to clients with `workspace.inlayHint.refreshSupport` (never at `initialize`, on no-op changes, or after `shutdown` response; in-flight save-round refreshes go out before `shutdown` response). Response is not read; send failure logs and still publishes diagnostics.

*Implementation:* `Rigor::LanguageServer::InlayHintProvider`, `InlayHintRefresh`, `Rigor::SigGen::InferredReturn` (without `sig-gen` alias folding / `::` qualification). *Pinned:* `inlay_hint_provider_spec.rb`, `inlay_hint_refresh_spec.rb`.

## Code actions

`textDocument/codeAction` (#2728) offers `quickfix` (suppression, rule docs) and `refactor.rewrite` (inferred signature), filtered by `context.only`. Quick fixes act only on `context.diagnostics` with `source: "rigor"` and string `code` (`Diagnostic#qualified_rule`, `plugin.<id>.<rule>` for plugins).

### Suppression

A `WorkspaceEdit` with one versioned `TextDocumentEdit` against the last-published diagnostic version. Withheld if buffer version differs, client lacks `workspace.workspaceEdit.documentChanges`, non-`.rb`, or unparseable. Offered only for in-source-suppressible rules (built-in check rules, `pre-eval.*`, `plugin.<id>.<rule>`), never run-level rules (`plugin_loader.*`, `rbs.coverage.*`, …) or `disable-next-line`. Positions are UTF-16.

| Action | Title | Edit |
| --- | --- | --- |
| On the line | `Suppress <rule> on this line` | On diagnostic's start line: appends `  # rigor:disable <rule>` (1 space less after trailing whitespace) before `\n`/`\r\n`, or appends ` <rule>` / `, <rule>` to an existing `# rigor:disable` marker. |
| In the file | `Suppress <rule> in this file` | Appends to first `# rigor:disable-file` if present; else inserts `# rigor:disable-file <rule>` after BOM (U+FEFF), shebang, and opening magic comments (`frozen_string_literal`, `encoding`, `typed`, …) using first line's ending. |

Offered at most once per (line, rule) and per (file, rule), and omitted if the marker already lists the rule. The line action is withheld (file action still offered) when the line ends inside a multiline literal/heredoc body/`\`-continuation/`=begin`..`=end` (not `NEWLINE`/`IGNORED_NEWLINE`), is at/after `__END__`, or ends in a non-`# rigor:disable` comment (`foo # note`, `#:`, `disable-file`, `disable-next-line`); a heredoc's opener line still takes it.

*Acceptance:* applying the edit removes the diagnostic and adds no `suppression.*` diagnostic. *Pinned:* `code_action_provider_spec.rb`, `suppression_edits_spec.rb`.

### Rule documentation

For a diagnostic with a `Analysis::RuleCatalog.documentation_url` (built-in rules), offers `Open the documentation for <rule>` running `rigor.server.openRuleDocumentation` with `[rule_id]`. `workspace/executeCommand` returns `null` and sends `window/showDocument` (`external: true`) if `window.showDocument.support` else `window/showMessage` (Info); unknown commands or undocumented rules return `InvalidParams`. Multi-folder clients register the command once (`editors/vscode/src/serverCommands.ts`).

*Implementation:* `CodeActionProvider`, `SuppressionEdits`. *Pinned:* `server_spec.rb` § "code actions".

### Writing the inferred signature

For an undeclared `def`, offers `Write the inferred signature of <Class>#<method> to <target>` (`<Class>.<method>` for singleton; relative `<target>`), kind `refactor.rewrite`. Uses `SigGen::Generator` (single-file `rigor sig-gen <file>` with project config) and `SigGen::Writer` dry-run merge; never renders RBS directly.

- **Offered when** (every `def` touched by `range`): on `self` or receiverless, not instance `initialize`; no rbs-inline (`#:` / `# @rbs`) on/above line; `sig-gen` classifies as `new-method` and emits without annotation line (excludes private/protected, `untyped` return, top-level `def`, unknown-receiver block `def`; `Struct.new do` follows sig-gen, `Class.new do` emits nothing).
- **Withheld when:** `context.only` absent or lacks `refactor`/`refactor.rewrite`; `context.triggerKind == 2` (`Automatic`); buffer version != last published diagnostic version, buffer != disk, or syntax error; `Configuration#effects_written?` is true; client lacks `documentChanges` and `changeAnnotationSupport`.
- **Target & edit:**
  - Non-existent target: `CreateFile` (`overwrite: false`, `ignoreIfExists: false`) + full insertion at start (withheld if client lacks `resourceOperations: ["create"]`).
  - Existing target: single insertion of new lines before merge insertion point, matching target `\r\n`/`\n`. Withheld if invalid UTF-8/RBS, unchanged, or any non-insertion diff. Open target edited at open version (withheld if dirty vs disk); unopened uses `version: null`.
  - Class shells: keeps only shells needed by the method (ancestors or referenced classes).
- **Preview:** Every edit carries change annotation `rigor.writeSignature` (`Write the inferred signature`, `needsConfirmation: true`, description = method's line).

*Acceptance:* inserted line equals `rigor sig-gen --print <file>`, leaving `rigor check` clean and `rbs validate` passing. *Cost:* runs `ProjectEnvironment.build` per request (reusing warm discovery tables for configured files). *Implementation:* `SignatureAction`, `TextInsertion`. *Pinned:* `signature_action_spec.rb`, `code_action_provider_spec.rb`.

## Definition

`textDocument/definition` (#143) answers every location the server can stand behind, or `null` ([ADR-119](../adr/119-discovery-fact-certainty.md) § "Amendment 2026-12-02"). No RBS or member site is read yet, so sets needing one answer `rbs_site_unavailable` or `site_unrecoverable`.

### The answer

- **Format & completeness:** `LocationLink[]` if `textDocument.definition.linkSupport`, else `Location[]`; refusal is `null`. Answers MUST hold every site of every candidate, uncapped and unchosen, sorted by path then offset (class/module headers with a superclass clause first).
- **Taints & closedness:** A tainted candidate set MUST NOT answer its first hit alone (#3662); it includes all plausible candidates (chain entries recording the name + off-chain project modules recording it on instance side). `Reflection.method_definers` reports `known?` and `closed?`; `definition` answers regardless of `closed?`, while editing features require `closed?`.
- **Fold reuse:** Uses `ProjectContext#fold_view_for` and `Reflection::DefinitionSites.for_fold` ([`reflection.md`](reflection.md)); MUST NOT fold twice for bundles, and MUST pass the fold-read bytes.
- **Refusals & logging:** Every `null` MUST be logged as one line on STDERR naming its reason. The reasons are a closed list: `no_target`, `syntax_error`, `buffer_unsynced`, `implicit_local`, `opaque_receiver`, `unknown_self`, `chain_truncated`, `stray_copy`, `singleton_hook`, `external_unknown`, `unsettled_no_definer`, `no_definer`, `refined`, `site_unrecoverable`, `target_moved`, `rbs_site_unavailable`, `generated`.
- **Scope & overrides:** Position request (§ "Request order and cancellation") in request scope (§ "The request scope"). Method answers start at the static class (enclosing `def` owner for implicit-self, else receiver type's class) and widen with overrides where the receiver may be a project subclass/includer/extender (`self`, or receiver not of exact class), or refuse if open (§ "Overrides", #3701).

### Positions

- Byte ranges + SHA-256 converted to UTF-16 via `LineIndex` over those same bytes (open buffer if open, else disk). Digest MUST be computed from parsed bytes (`Cache::FileDigest.hexdigest`), never path-memoised.
- `def` sites match by node id + name + source fingerprint + lexical nesting (no name fallback). File's `def` sites = handle node + all matching `def` rows; whole only if handle names `def` of that name and slot is neither possible nor contested (else member reader must supply or `site_unrecoverable`).
- Missing site from any contributing file -> `null` (`site_unrecoverable` or `target_moved`).
- MUST NOT persist positions, add them to discovery tables/seed bundles/cache keys, or read first-seen/project-wide def-node slots.
- RBS sites MUST parse the current `.rbs` file on disk (never loaded environment, synthetic/`virtual:` buffers, or non-existent paths).

### Targets

| Under the cursor | Answer |
| --- | --- |
| Local, parameter, block parameter | Its declaration (no fold/typing). Implicit `it` (by node type) / numbered param: `implicit_local`. |
| Constant naming project class/module; `class`/`module` header | Every header and constant write declaring it across all files. |
| Constant RBS alone declares | Every RBS declaration of the type name. |
| Value constant; literal `const_set` on `self` | Every write. |
| Method call's name | Sites of its candidate set (below). |
| `def`'s name | That `def`, plus other `def`s of its key when whole. |
| `Foo.new` | Project `self.new` if resolved; else `initialize`; else class's own sites. |
| Anything else | `no_target`. |

Receiver class/side come from its type (as hover maps them). Unions answer the union of members (any member refusal refuses the request). `Dynamic`, `top`, `bot`, intersection, or union holding one -> `opaque_receiver` (also for receivers from § "The typed lane" fallback sources). Unknown `self` / `class << self` -> `unknown_self`. Implicit-self call in a `def` of a self-extending or `module_function` module answers the union of instance and singleton sides.

### Locals

Resolved from buffer's Prism tree by `Reflection::LocalBinding`:

- **Scope:** Bound per Prism `depth` (program, `def`, `class`/`module`/`class << x`, block, lambda). Block writes to outer locals answer outer declarations; block params shadow; `def`/`class` bodies see no outer locals (`no_target`). `def` receiver and `class` superclass read in outer scope.
- **Declaration:** Earliest source-order declaring occurrence (param, block-local `|;x|`, write, op-write, multiple/for/rescue/pattern/left-literal-`=~` capture; differs from parser order only for heredoc interpolations). `^x` reads pinned binding. Named regexp captures fall back to unique `(?<x>` / `(?'x'` text match, else whole regexp.
- **Specials:** `...` arg -> `...` param; anonymous `*`/`**`/`&` param -> itself; anonymous arg / `**nil` -> `no_target`; implicit `it` / numbered param -> `implicit_local` (local named `it` -> itself). `local_variable_set` symbol, `eval`-only name, or string -> `no_target`; `binding`/`eval` in scope does not block Prism declarations.
- **Cursors & ranges:** Cursor right after identifier counts (not after anonymous `*`/`**`/`&`/`...`). `Location.range` / `targetSelectionRange` = declared name; `targetRange` = whole declaring node; `originSelectionRange` = name under cursor.
- **Errors & log:** Unopened/desynced -> `buffer_unsynced`; parse error -> `syntax_error`. Log: `definition: null (<reason>) for <uri>`.

### The candidates of a method

For `(class, side, name)`:

1. **Hits:** First resolution-chain entry recording the name (and subsequent entries while possible; all entries under undischarged order mark; entries removing via literal `undef`/`remove_method`/`undef_method` are asked past).
2. **Block definitions:** Project `def`s in `included`/`prepended`/`class_methods` blocks on the target side (#3606).
3. **Unnamed mixins:** Under unnamed-mixin mark or mixin hook on chain, every off-chain project module recording the name.
4. **Object extensions:** Project modules passed to `extend` or prepended to an object's singleton class that record the name.
5. **Unattributed definitions:** Ownerless `def`s of the name (nested `def`s in a class's `def` only when that class is an instance-side chain entry).
6. **Under a taint:** Every chain entry and every off-chain project module (instance side) recording the name.
7. **Externals:** External entries that may answer ahead of last hit (or anywhere among mixins under order mark).

| Set condition | Answer |
| --- | --- |
| Chain cut, or stray singleton copy | `chain_truncated`, `stray_copy` |
| Singleton-side hook edge ahead of last hit | `singleton_hook` |
| Refinement in effect on receiver/chain, or unreadable | `refined` |
| External neither RBS-known nor project-declared | `external_unknown` |
| External project-declared module with non-trivial direct body statement (not constant write, nested decl, `extend ActiveSupport::Concern`, or concern block), or missing `extend` | `external_unknown` |
| No hit + unknown-mixins mark | `unsettled_no_definer` |
| No hit + order marks only | RBS declarations of externals declaring name; `no_definer` if none |
| No hit, no external, no mark | `no_definer` (never `method_missing`) |
| Otherwise | Sites of 1–6 + RBS declarations of externals declaring name (plugin/synthetic without literal -> `generated`) |

*Known limits:* Open-ended dynamic shapes outside discovery tables; witness residuals (`g1`, `r3b`, `mp`) are catalogued in [`inference-engine.md`](inference-engine.md).

### Lanes

- **Locals:** MUST NOT run discovery fold or type file.
- **Syntactic lane:** Constants, headers, `def` names, and unblocked implicit-self calls in an owned `def` MUST NOT type the file.
- **Typed lane:** Everything else types the buffer once via `ProjectContext#with_scope_index` and reads `PositionIndex#fold` without re-folding.

### The syntactic lane

Reads Prism tree at cursor and `ProjectContext#fold_view_for` elsewhere; MUST NOT call `ScopeIndexer.index`.

- **Buffer:** Answers only for fold-read files (others: `def` name -> `def`, all else -> `no_target`).
- **Self call & both sides:** Receiverless call with no block/lambda/`class`/`module`/`class <<` between it and `def` (param defaults count). Unowned `def`s go to typed lane. Self-extending / `module_function` modules union both sides (error on either side refuses; `no_definer` if neither has definer).
- **Implicit tail & no hit:** Implicit tail (`Object`, `Kernel`, `BasicObject`, `Reflection.implicit_tail_definers`) joins unless `BasicObject` instance without `Object`; RBS on tail -> `rbs_site_unavailable`, unknown superclass -> `external_unknown`. No hit -> `unsettled_no_definer` / `no_definer` / `rbs_site_unavailable` / `external_unknown`.
- **Class macro & dynamic mark:** Project entry ahead of first hit naming method in a non-definer call (`delegate`, `alias_attribute`) -> `site_unrecoverable`. Project entry up to and including first hit with dynamic mark (`Inference::DefinerCandidates.dynamic?`) -> `site_unrecoverable` (behind first hit does not refuse).
- **Ownerless `def`s & rows:** Concern-block `def` joins on target side; nested `def` joins on enclosing class's instance side; `class << expr` receiverless `def` joins instance side like `def expr.name`. Moved file with ownerless row -> `target_moved`; non-`def` ownerless row -> `site_unrecoverable`.
- **Refinements:** Checked on every chain entry (all external spellings, entry's own side) and `Object`/`Kernel`/`BasicObject`; budget cut -> `refined`.
- **Constants & headers:** `Reflection::ConstantBinding.resolve` under `Reflection::DefinitionSites#lexical_place` (`Module.nesting`, `self`; never derived from tree; non-`self` `class << expr` / `def expr.name` or lost chain -> `unknown_self`). Project class/module -> headers + writes; RBS-only -> `rbs_site_unavailable`; value/untyped/ambiguous -> `site_unrecoverable`; unknown -> `no_definer`. Ancestor/top-level bindings (without leading `::`) refuse `site_unrecoverable` when: chain is *open* (order mark, cut, expression/constant-write superclass, constant-bound chain entry, or class-object order mark/cut; un-signatured gem ancestors do not open chain) and project holds another constant of first segment; path tail found via head's ancestor; nearer scope/ahead ancestor has literal `const_set` or file has literal `const_set`/`autoload` (or buffer has one on any receiver for non-innermost binding); or `class << self` buffer body declares first segment. RBS-known ancestor declaring name -> `rbs_site_unavailable`; `BasicObject` top-level read -> `no_definer`. Header last segment / class-creating constant write -> `Reflection::DefinitionSites#declared_name` (value constant write -> `site_unrecoverable`); other header segments/superclass -> constant reference.
- **Locations:** Converted via `LineIndex` over buffer / other open doc / disk bytes; stale open doc vs fold -> `target_moved`.

### The typed lane

Handles calls with receivers, blocked/top-level implicit-self calls, and implicit-self calls in unowned `def`s, reading typer scope + cached `PositionIndex#fold` (unfolded file -> `no_target`).

- **Receiver class & `ReceiverSource`:** `CheckRules::ReceiverPredicates.concrete_class_name` (`x&.m` drops `nil`). `opaque_receiver` when type names no class or `DefinitionProvider::ReceiverSource` traces a value (through parens, `begin`/`rescue`/`else`, rescue modifier, `if`/`unless`/ternary, `&&`/`||`, local writes) to:
  1. a method call (except `Foo.new` on a constant with no project singleton `new`), `super`, or `yield`;
  2. a block/lambda param, multiple-assign/`for`/`rescue =>`/pattern target, or op-write;
  3. a global/class variable or non-class constant;
  4. an ivar written from a non-literal, named by literal `instance_variable_set`, written/potentially-written by a descendant/includer, read outside instance `def`, or passed/used in `extend`/`include`/`prepend`/`define_singleton_method`/`singleton_class`/`instance_eval`/`instance_exec`/`Source::ReflectiveCall`/`extend_object`;
  5. a scope local used as receiver/arg of those reflective calls, `self`, `extend_object` arg, `class << x`, or `def x.name`.
- **`self` & both sides:** `self` read from typer only when intervening blocks are `Inference::SelfPreservingBlock` (#316) and enclosing `def`s are in `self`-preserving places (e.g. `included do`); otherwise (top-level, top-level/singleton `def`, `class << self` for non-`Module` methods) -> `unknown_self` (also for ivars/implicit-self/`super`). Both sides unioned for `module_function`/self-extending modules.
- **Unions, visibility, `Foo.new`, plugins, overrides:** Unions union member sites (any member refusal refuses; `nil&.m` -> `no_definer`). Non-`self` receiver hitting private/protected entry or top-level `Object` `def` -> `no_definer`. `Foo.new` tries singleton `new` -> `initialize` -> class's own sites (if `no_definer`/`rbs_site_unavailable`). Plugin `synthetic-method`/`dynamic_return` (`MethodDispatcher.plugin_member_answers?`) -> `generated`. Widened per § "Overrides" (except exact-class constant, literal, or `Foo.new`).

### Overrides

Every `self` call and non-exact-class typed receiver widens with `Reflection::DefinitionAnswer.with_descendants` / `Overrides.descendants` (static class's refusal stands; refuses with first intervening external, class-macro, or dynamic-mark entry). `Overrides.open_includers?` is true for every project module's instance side unless self-extended (`extend self` / `module_function`), refusing `unknown_self` / `opaque_receiver`.

To cover files outside the fold, `DefinitionProvider::Corpus` parses project Ruby files (`.rb`, `.rake`, `.ru`, `.gemspec`, `.thor`, `Rakefile`, `Gemfile`, shebang `bin/`/`exe/`; excluding `vendor/bundle`, `.bundle`, `node_modules`, dot-dirs) cached by `(digest, target_ruby)` in `CorpusCache`:

- **Non-fold files:** Declarations subclassing/mixing in static class or its `holder_names` (last-segment match) join to a fixpoint; if a joined declaration's text spells the method (or setter attr), uses dynamic definition (`define_method`, `alias_method`, `method_missing`, `class_eval`, `send`, `delegate`), mixes in an undeclared module, or is unreadable, widened answers are open.
- **Unplaceable mixins (`Corpus#wild?`):** Mixin on non-constant (`x.extend(M)`, `base.include(M)`, `Source::ReflectiveCall`, `x.singleton_class.include(M)`, `extend_object`) or top-level unknown module refuses all typed/widened answers (`unknown_self` / `opaque_receiver`). Unplaceable mixin on project class/module refuses answers whose chain/holders match `reached_names` (last segment). Excludes literal-only `include(...)`, non-1-arg `extend_object`, and `Const.new(...)` args on unnamed objects where `Const` is a non-singleton-`new` project class. Unparseable disk files read as empty; unparseable open docs refuse everything.
- **Hook mixins:** Mixins on `included`/`extended`/`prepended`/`inherited` parameters land on holders + owner; refuse when mixed-in module may define the name (RBS-known declaring it, project module recording/tainted/external, outside/unknown module).

*Known limits:* Gem subclasses (e.g. Devise controllers), runtime method names, non-literal `send`, `const_get`/`eval` modules.

`rigor definition` reads the same answer through `DefinitionProvider#locate`, before it is rendered as locations ([`navigation.md`](navigation.md)).

*Implementation:* `DefinitionProvider` (`SyntacticLane`, `TypedLane`, `ReceiverSource`, `Corpus`, `CorpusFacts`, `Target`, `Files`), `CorpusCache`, `Reflection::DefinitionAnswer` (`Absence`, `Overrides`), `DefinitionSites`, `LocalBinding`, `Reflection.method_definers`, `ConstantBinding.resolve`. *Pinned:* `definition_witness_spec.rb`, `definition_position_witness_spec.rb`, `definition_provider_spec.rb`, `syntactic_lane_spec.rb`, `target_spec.rb`, `typed_lane_spec.rb`, `definition_typed_witness_spec.rb`, `receiver_source_spec.rb`, `corpus_spec.rb`, `corpus_facts_spec.rb`, `corpus_cache_spec.rb`, `definition_answer_spec.rb`, `constants_spec.rb`, `local_binding_spec.rb`; tools `tool/definition_oracle.rb`, `tool/definition_census.rb`.

## References

`textDocument/references` (#3567, [ADR-136](../adr/136-references-and-rename.md) R3) answers calls the server can stand behind and reports what it omits.

### The answer

- Declares `referencesProvider`; returns `Location[]` or `null`.
- **Targets:** `def` name (owner/sides via `DefinitionSites#def_key`; outside analysis -> `definer.outside-analysis`) or call message (call, attr write, compound write, multi-assign call target; single closed target via `Reflection.method_definers`; split family -> `site.split-receiver`). Other positions -> `no_target`.
- **Results:** Exact `bound` rows from tier-2 ledger (including `bound` `super` at keyword; `def` rows only if `context.includeDeclaration`), sorted by path then offset; `foreign`, `inert`, `other_name`, and `unresolved` rows are excluded.
- **Notifications & logs:** `null` logs `references: null (<reason>) for <uri>` on STDERR and sends `window/showMessage` (type 3): `Rigor: no references here (<reason>).`. When unresolved rows or unclassified files exist, sends before responding:
  - `window/logMessage` (type 4) every request listing each unresolved row (`path:line:column shape reason`, 1-based) and unclassified file;
  - `window/showMessage` (type 3) once per `(family, world_token)` counting shown references, unresolved sites (untyped receiver count + deadline-skipped file count), and unclassified files.
- **Request rules:** Project request (§ "Request order and cancellation") in request scope (§ "The request scope"); reads `world_token` every request (#3634).

### The world it reads

- **Corpus (`References::Corpus`):** All non-vendored, non-gitignored text files under project root (wider than `paths:`), each assigned one kind.
- **Fold & buffers:** `ProjectContext#fold_view_for` (request buffer replaces its file; non-fold Ruby files typed against it). Other open documents are read from disk; dirty sibling buffers are not inputs (ADR-124 WD2), and their open rows are `world.unsaved`. Locations convert via `LineIndex` over the row's bytes.
- **Typing deadline:** Stops typing other files after 2 s (`ReferencesProvider::TYPING_DEADLINE`; cursor file always typed, others in path order). Cold world build (`fold_view_for` + `MixinScan`) and first-time RBS definition builds (`Environment::DefinitionBuildClock`) are excluded from the 2 s budget (#3723). Un-typed call rows become `world.incomplete`.

### The ledger's tier 2

Tiers 0–1 (`References::OccurrenceScan`) classify identifier matches by syntax; tier 2 (`References::Ledger`) decides open rows for the cursor definer's family:

- **Family `F` / `H` (WD2):** `F` = sides defining the name in `H`; `H` = ancestors (`Scope::ResolutionChain`) and project descendants (`References::ReverseAncestry`) of `F` + project ancestors of those descendants, to a fixpoint (`Object`/`Kernel`/`BasicObject` join `H` when `F` has a class instance side and project defines the name on them). `module_function` puts both sides in one family.
- **Open includer set:** Open when object-extended, or when non-constant/non-`self` `include`/`prepend`/`extend` names it or takes an unknown module (`References::MixinScan` over corpus Ruby files; literals and call-arg matchers excluded; kept between requests by file content and target Ruby, `LanguageServer::MixinScans`). Constant-write aliases (`CorpusCensus` across all corpus Ruby files, including literal/dynamic `const_set`) and unnamed object extensions (`Inference::ObjectExtensions`) open every module's includer set (unknown external constant paths do not). Agrees with definition on `h5`, `h6`, `h7`, `h7b`, `ty2`.
- **What is typed:** a file is typed only when it holds an open call-shaped row, and a `def` in it is entered only when it holds one at any depth (a heredoc's interpolation included). The file's tables (instance and class variables, constants, method discovery) are still built from every `def`. The rows, verdicts, targets and reasons MUST equal those of a full index of the file, except that a method return inferred inside a recursion cycle may read `Dynamic[top]` in one and a type in the other, because the return memo depends on which method of the cycle is asked first ([ADR-84](../adr/84-cross-file-return-memo-scoping.md) WD6) (`spec/rigor/references/ledger_def_scoped_typing_spec.rb`).

| Row | Verdict |
| --- | --- |
| `def` | `bound` if owner side in `F`; `foreign` if placed outside `H` (not `Object`/`Kernel`/`BasicObject`, or closed module with no descendant in `H`); else `definer.unowned` (`definer.outside-analysis` if outside fold). |
| `super` | Lookup past `def` owner (`ancestors_start`); `site.open-mixin-self` on open module; `site.unknown-self` in block; `definer.unowned` / `definer.outside-analysis`. |
| Signature word (`.rbs`, rbs-inline) | `mention.unparsed`. |

**Call verdicts** (receiver sides + descendants `RT`; open module -> `site.open-mixin-self` for implicit `self`, else `surface.incomplete-hierarchy`; first matching rule wins):

| Condition | Verdict |
| --- | --- |
| `self` unknown and receiver reads it | `site.unknown-self` |
| Receiver type has `Dynamic` or `top` | `site.untyped-receiver` |
| Receiver is lower bound (`References::ValueSources` traces to inferred param, `self`/ivar under `ReceiverReads#self_open?`, globally-writable ivar, overridable call / untyped-receiver project-defined call, class/global var, or `yield`) | `site.lower-bound-receiver` |
| Answered by plugin `dynamic_return` | `site.plugin-answered` |
| Rooted at local written in loop/block/lambda of same `def` | `site.fragile-flow` |
| Type names no class, or instance of `Object`/`BasicObject`/`Kernel` | `site.unresolved-class` |
| Lookups land both inside and outside `F` | `site.split-receiver` |
| Lookup lands on unplaced definer outside `F` | `surface.incomplete-hierarchy` |
| Lookup set not closed | `surface.open` (removal/rewritten/unnamed mixin), `definer.unowned` (block/unattributed `def`), else `surface.incomplete-hierarchy` |
| No definer found | `site.forwarding-receiver` (non-`BasicObject` `method_missing`), else `site.unresolved-class` (`site.forwarding-super` for `super`) |
| All lookups land in `F` | `bound` (unless compound write -> `site.paired-accessor`) |
| All lookups land outside `F` | `foreign` |

`bound`/`foreign` becomes `surface.incomplete-hierarchy` if an open off-`F` module defines the name on instance side or `F` computation was cut (and `foreign` if `F` has an open module). `x&.name` skips `NilClass`. Visibility checks first entry on chain (`ZSUPER` included); inaccessible private/protected -> lands nowhere; contested visibility -> not closed.

*Known limits:* No reflective spelling ([ADR-132](../adr/132-reflective-call-view.md) is R5b); values passed via overridden external calls into parameters are not lower-bounded. *Implementation:* `ReferencesProvider`, `References::Ledger` (`Family`, `ReverseAncestry`, `MixinScan`, `Lookups`, `VerdictRules`, `ReceiverReads`, `FileSites`, `ReceiverClasses`), `ObjectExtensions`. *Pinned:* `ledger_spec.rb`, `reverse_ancestry_spec.rb`, `mixin_scan_spec.rb`, `must_not_break_corpus_spec.rb`, `references_provider_spec.rb`.

## Rename

`textDocument/prepareRename` and `textDocument/rename` (#2730, [ADR-136](../adr/136-references-and-rename.md)) rename a local variable, parameter, or block parameter of the open buffer when every spelling is classified and unreachable by unfixed spellings. Method names refuse with `target.method`; other positions return `null`.

### The answer

- Declares `renameProvider: { prepareProvider: true }` if `textDocument.rename.prepareSupport`, else `renameProvider: true`.
- `prepareRename`: `{ range, placeholder }`, `null`, or refusal (cursor right after name counts).
- `rename`: recomputes from buffer (never trusts `prepareRename`); returns versioned `WorkspaceEdit` (`TextDocumentEdit` in `documentChanges`) editing name tokens only (except `x:` shorthand -> `x: total`, inserted after key), UTF-16 ranges, never touching strings/heredocs/comments/symbols/`__END__`. Same-name returns empty edits.
- Refusals return `RequestFailed` (`-32803`): `Cannot rename: <first reason> (line <n>) [<code>]` (line omitted if none), `data` = all `{ code, sites }` reasons.
- Position requests (§ "Request order and cancellation"); neither folds nor types.

### The local table

Closed reason list (`rename` reports all standing reasons, else new-name reasons):

| Code | Refuses when | Sites |
| --- | --- | --- |
| `local.buffer-unsynced` | Document unopened or out of sync | none |
| `client.cannot-apply` | Client lacks `workspace.workspaceEdit.documentChanges` | none |
| `local.unparsed` | Buffer has syntax error | none |
| `target.method` | Target is a method name (method rename not available yet) | the name |
| `local.implicit` | Target is implicit `it` or numbered parameter | none |
| `local.anonymous-parameter` | Target is anonymous `*`/`**`/`&` parameter or `...` | the parameter |
| `local.reflective` | Scope or inner block/lambda can read/write local by name (below) | each spelling |
| `local.keyword-parameter` | Required/optional keyword parameter of `def`/block/lambda | declaration |
| `local.named-capture` | Assigned by regexp named capture | each capture |
| `local.unclassified` | Prism `depth` vs `Reflection::LocalBinding` mismatch | each spelling |
| `local.new-name-invalid` | `<name> = nil` fails to parse as single local write, or `it` | none |
| `local.new-name-taken` | Re-parse differs and same/enclosing/nested scope has local of new name | each declaration |
| `local.would-shadow-call` | Re-parse differs and scope/inner block calls new name without receiver | each call |
| `local.warning-change` | Unread local (no `read` role; op-write is not a read) adds/drops leading `_` | declaration |
| `local.rebinds` | Re-parse differs and neither `new-name-taken` nor `would-shadow-call` applies | none |

- **`local.reflective` (`#reflective?` / `#reflective_sites`):** Nine reflective methods (`binding`, `local_variables`, `local_variable_get`, `local_variable_set`, `local_variable_defined?`, `eval`, `instance_eval`, `class_eval`, `module_eval`):
  - *Scope:* first 6 on any receiver, or last 3 with an argument (block form excluded), refuse current scope and enclosing scopes up to nearest `def`/`class`/`module`.
  - *Def:* all locals (incl. blocks) in a `def` named after a reflective method.
  - *Program scope:* file names `TOPLEVEL_BINDING` or `ERB` (constant or literal symbol/string).
  - *File:* literal symbol/string of any of the 9 names; `TracePoint`/`DebugInspector`/`set_trace_func`/`add_trace_func`/`binding_of_caller`/`of_caller` (constant, call, or literal symbol/string); or `binding` on non-`self` receiver (`blk.binding`). Adjacent string literals join before comparison; interpolated strings and comments are excluded.
- **Re-parse (ADR-136 WD9 gates 4–5):** Edited buffer MUST re-parse without error to identical node classes, non-location fields, `depth`, and `locals` (with new name; expanded shorthands compared as value). Collision = whatever re-parse changes (no separate visibility rule; harmless shadowing and argument-taking calls that stay calls are allowed).
- **Limits (not refused):** Callees reading a passed block's `Proc#binding` in another file; non-literal `send(name)`; `NameError#local_variables`; external `TOPLEVEL_BINDING`/`ERB`/`TracePoint`/handles; `Method#parameters`/`Proc#parameters`. Comments (incl. rbs-inline) are not edited.

*Implementation:* `RenameProvider`, `LocalRename`, `Reflection::LocalBinding` (`ReflectiveSpelling`). *Pinned:* `local_rename_witness_spec.rb`, `local_rename_spec.rb`, `rename_provider_spec.rb`.
