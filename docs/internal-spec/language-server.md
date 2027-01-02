# `rigor lsp`: the Language Server

Status: **Draft, binding on the implementation.** Normative contracts of `rigor lsp` ([ADR-19](../adr/19-language-server-packaging.md); user guide: [manual ch. 9](../manual/09-editor-integration.md)). Changes to this behaviour MUST update this page in the same PR.

Keywords MUST, MUST NOT, SHOULD, and MAY follow [RFC 2119](https://www.rfc-editor.org/rfc/rfc2119).

## Positions

The server declares `positionEncoding: "utf-16"`. Every `character` sent and read MUST count UTF-16 code units (`LineIndex` converts at the boundary from internal byte columns):
- **Source text:** Converted against the text the column came from (published diagnostics against analysis bytes). Client buffers are UTF-8 regardless of magic comment; disk reads use magic-comment encoding (`Shift_JIS` → `cp932`) only when line UTF-16 lengths match the client's, else UTF-8. Leading UTF-8 BOM counts zero units.
- **Line endings & clamping:** Lines end at `\n` (`\r` excluded). Columns past line end clamp to line end; mid-character columns round down; invalid byte sequences count 1 unit per maximal subpart (`String#scrub`). Diagnostics are point ranges (`start == end`).

## Request Order, Cancellation, and Malformed Input

Messages run sequentially in read order while reading ahead for queued cancellations/edits:
- Every request gets one response; notifications run in read order without responses.
- `$/cancelRequest` (notification with Integer/String `params.id`) cancels queued requests with `RequestCancelled` (`-32800`); `initialize` and `shutdown` are never cancelled.
- **Stale requests (`ContentModified` `-32801`):** A queued position request (`hover`, `inlayHint`, `codeAction`, `signatureHelp`, `completion`, `documentSymbol`, `selectionRange`, `definition`, `prepareRename`, `rename`) behind a queued `didChange` for its document (or `references` behind a `didChange` for *any* document, [ADR-136](../adr/136-references-and-rename.md)) MUST NOT run and MUST answer `ContentModified` before applying the `didChange`.
- **Framing & malformed messages:** Malformed messages MUST NOT end the session (logged to STDERR; reading continues). Headers end in `\r\n` or `\n` (last `Content-Length` wins). `Non-StandardError` exceptions and response write failures end the process; EOF exits cleanly (`0` if `exit` never arrived).

| Condition | Response / Behaviour |
| --- | --- |
| Missing `Content-Length` or invalid JSON body | `ParseError` (`-32700`), `id: null`. |
| Non-object JSON, missing `method`/`result`/`error`, or non-scalar `id` | `InvalidRequest` (`-32600`), `id` if Integer/String else `null`. |
| Response without `method` | Ignored (never answered). |
| Missing/non-object `params` or required member (`textDocument`, `position`, `uri`, …) | Request: `InvalidParams` (`-32602`). Notification: logged & dropped. |
| Unappliable `didChange` (once `uri` is known) | Keep prior text, mark document desynced, publish empty diagnostics (cleared only on full-text change or reopen). |
| Any other `StandardError` in handler/provider | Request: `InternalError` (`-32603`). Notification: dropped. |

## Request Scope, Cache, and Effects

- **Request scope:** Typing requests (`hover`, `inlayHint`, `codeAction`, `signatureHelp`, `completion`, `definition`, `references`) run inside a request scope: every discovery-handle file parses at most once per request; thread-local run-scoped memos release on exit; answers MUST match `rigor check` (except compact `Outer::Flat` `Module.nesting` rehydration). Withheld requests open no scope.
- **Position-index cache ([ADR-134](../adr/134-read-ledger.md)):** Caches current-buffer parse and typed scope index keyed by buffer entry identity (never URI/version/generation; LRU-bounded). Cached answers MUST match uncached execution under [ADR-87](../adr/87-null-build-floor.md) stat validation (whole-second mtimes are never trusted without re-hashing, #1586). Unsaved sibling buffers are not inputs ([ADR-124](../adr/124-editor-publish-cross-file-discovery.md)) unless moving required features. World revalidation checks configured files, signatures, and `Plugin::IoBoundary` rows once per request scope.
- **Effects (`effects.lsp`):** Server runs with `Configuration#for_editor` (effect collection off unless `effects.lsp: true`). `effects.lsp` is excluded from effect cache keys/snapshots, while `effects_mode` triggers world rebuilds on toggle; when suppressed, no `effect.*` diagnostic emits.

## Editor Settings

Presentation-only settings under section `rigor` (`initializationOptions` on `initialize`; full-replacement `settings` on `workspace/didChangeConfiguration`, triggering re-publish; `null` leaves unchanged). Unknown keys or wrong-typed values MUST be ignored and logged to STDERR (`rigor-lsp: ignoring ...`), never returning an error.

| Key | Type | Default | Effect |
| --- | --- | --- | --- |
| `diagnostics.minimumSeverity` | `"error" \| "warning" \| "info" \| "hint"` | `"hint"` | Filters published LSP diagnostics by severity (still publishes `[]` to clear markers). |
| `inlayHints` | `{ kind => Boolean }` | `{}` | Toggles inlay-hint kinds (omitted defaults on; project `.rigor.yml` `lsp.inlay_hints` `false` overrides editor `true`). |

## Inlay Hints

`textDocument/inlayHint` answers on the open buffer inside `range` with UTF-16 positions (`[]` if unopened, desynced, unparseable, or all kinds off). Never substitutes weaker types when withheld:
- **Type labels:** Withheld for `Dynamic` (`untyped`), types carrying `Dynamic`, `top`, or `bot`. Unions > 3 non-`nil` arms truncate (`+ | …`); labels > 100 chars truncate keeping trailing `?` / `| nil`.
- **Loops & blocks:** Inside `while`/`until`/`for`/block/lambda, or after `for` in the same local scope, value-precise `variableTypes`/`blockParameterTypes`/`returnTypes` are withheld; inside implicit `Kernel#loop`, all `variableTypes` and `blockParameterTypes` are withheld.
- **Refresh:** Sends `workspace/inlayHint/refresh` when effective enabled kinds change after config reload (if client supports it).

| Kind | Placement & Label | Withheld when |
| --- | --- | --- |
| `variableTypes` | `: T` after first binding in scope | Literal/`X.new`/unary/copied RHS, reassigned, op-assigned, multi-assign, `rescue =>`, `for`, or pattern. |
| `blockParameterTypes` | `: T` after required/optional block param | Numbered params and `it`. |
| `returnTypes` | `-> T` after `def` params/name | RBS or inline (`#:`/`# @rbs`) declared, top-level `def`, non-`self` `def`, or `initialize`. |
| `parameterNames` | `name:` before positional arg | `< 2` positional args, splat/`...`, arg shares name, non-single-class/`Dynamic`/union receiver, disagreeing/rest overloads, `send`/`[]`/writer/operator, or keyword/block args. |

## Code Actions

`textDocument/codeAction` responses are filtered by `context.only`; quick fixes act only on `source: "rigor"` diagnostics with string `code` (`qualified_rule`).
- **Suppression (`quickfix`):** Emits versioned `TextDocumentEdit` (`Suppress <rule> on this line` / `Suppress <rule> in this file`) when buffer version matches, client supports `documentChanges`, file is `.rb`, and rule is in-source-suppressible (never run-level rules or `disable-next-line`). Line action is withheld on multiline literals/heredoc bodies/`\`-continuations/`__END__`/non-`# rigor:disable` comments (file action inserts after BOM/shebang/magic comments).
- **Rule documentation (`quickfix`):** For built-in rules with `documentation_url`, offers `Open the documentation for <rule>` via `rigor.server.openRuleDocumentation` (`window/showDocument` or `window/showMessage`).
- **Writing inferred signatures (`refactor.rewrite`):** For undeclared `self`/receiverless `def`s (excluding `initialize`, top-level, private/protected, `untyped` return, inline-annotated), offers `Write the inferred signature of ... to <target>` using `SigGen::Generator` + `Writer` when `context.only` includes `refactor(.rewrite)`, not automatic trigger, buffer matches published version and disk, `effects:` is unset, and client supports `documentChanges` + `changeAnnotationSupport` (+ `create` if target file is missing).

## Definition

`textDocument/definition` answers every site the server can stand behind (`LocationLink[]` if `linkSupport` else `Location[]`), or `null` (every `null` MUST log `definition: null (<reason>) for <uri>` to STDERR).

The reasons are a closed list: `no_target`, `syntax_error`, `buffer_unsynced`, `implicit_local`, `opaque_receiver`, `unknown_self`, `chain_truncated`, `stray_copy`, `singleton_hook`, `external_unknown`, `unsettled_no_definer`, `no_definer`, `refined`, `site_unrecoverable`, `target_moved`, `rbs_site_unavailable`, `generated`.

- **Completeness & positions:** Answers hold all sites of every candidate, sorted by `(path, offset)` (no first-hit truncation). Uses SHA-256-verified bytes (`def` sites require matching node id, name, parse fingerprint, and nesting; missing contributing site → `site_unrecoverable` / `target_moved`). RBS sites read `.rbs` files on disk (`rbs_site_unavailable` when unrecoverable).
- **Targets & lanes:**
  - *Locals:* Bound per Prism `depth` (earliest source-order declaration; `^x` reads pinned binding; `...`/anonymous `*`/`**`/`&` params answer themselves; `it`/numbered params → `implicit_local`). Never runs fold or typing.
  - *Syntactic lane:* Constants, headers, `def` names, and unblocked owned implicit-self calls resolve via fold without typing (`module_function`/self-extending modules union both sides).
  - *Typed lane:* Calls with receivers, blocked/top-level implicit-self calls, and `Foo.new` resolve via cached scope index + `Overrides` (`self` and non-exact receivers widen across project descendants and corpus files; open module includers refuse unless self-extended). `Dynamic`/`top`/`bot`/untraceable receivers → `opaque_receiver`; unknown `self` → `unknown_self`.

## References

`textDocument/references` answers `Location[]` (`bound` rows from tier-2 name ledger, including `bound` `super` and `def` when `includeDeclaration`, sorted by `(path, offset)`), or `null` (STDERR log + `window/showMessage` notice).
- **Targets:** `def` name (outside analysis → `definer.outside-analysis`) or call/attr/compound-write message with single closed family (split family → `site.split-receiver`).
- **World, deadline, and notices:** Reads corpus text files against current cursor buffer (dirty siblings → `world.unsaved`), typing other files up to a 2 s deadline (excluding cold world/RBS build; cut files → `world.incomplete`). Emits `window/logMessage` (unresolved/unclassified list) and per-`(family, world_token)` `window/showMessage` summary when unresolved rows or unclassified files exist.
- **Verdict precedence:** `site.unknown-self` → `site.untyped-receiver` → `site.lower-bound-receiver` → `site.plugin-answered` → `site.fragile-flow` → `site.unresolved-class` → `site.split-receiver` → `surface.incomplete-hierarchy` → `surface.open` / `definer.unowned` → `site.forwarding-receiver` / `site.forwarding-super` → `bound` (`site.paired-accessor` for compound write) / `foreign` (downgraded to `surface.incomplete-hierarchy` if `F` computation was cut or open off-`F` module defines it).

## Rename

`textDocument/prepareRename` and `textDocument/rename` rename local variables, parameters, and block parameters of the open buffer when all spellings are classified and unshadowed (`prepareRename`: `{ range, placeholder }` / `null` / refusal; `rename`: versioned `TextDocumentEdit` editing name tokens only, expanding `x:` shorthands to `x: new_name`). Refusals return `RequestFailed` (`-32803`) with `Cannot rename: <first reason> (line <n>) [<code>]` and all `{ code, sites }` reasons in `data`.

- **Closed reason codes:** `local.buffer-unsynced`, `client.cannot-apply`, `local.unparsed`, `target.method`, `local.implicit`, `local.anonymous-parameter`, `local.reflective`, `local.keyword-parameter`, `local.named-capture`, `local.unclassified`, `local.new-name-invalid`, `local.new-name-taken`, `local.would-shadow-call`, `local.warning-change`, `local.rebinds`.
- **`local.reflective`:** Refuses when scope/enclosing scopes invoke `binding`/`local_variables`/`local_variable_*`/`eval`/`*_eval` (with arg), `def` is named after one, program names `TOPLEVEL_BINDING`/`ERB`, or file spells reflective/trace/caller names.
- **Re-parse equivalence ([ADR-136](../adr/136-references-and-rename.md)):** Edited buffer MUST re-parse without error to identical node classes, non-location fields, `depth`, and `locals` (modulo new name).
