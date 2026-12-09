# `rigor lsp`: the language server

Status: **Draft, binding on the implementation.** This page holds the contracts of `rigor lsp` that a
client or a later change must keep: positions (#2795), request order and cancellation (#3493), the request scope (#3493), the position-index cache (#3493), effects in the editor (#3665), the editor settings
(#2726), inlay hints (#2727), code actions (#2728), definition (#143), references (#3567) and rename (#2730). The rest of the server's behaviour is described in [`docs/design/20260517-language-server.md`](../design/20260517-language-server.md)
and [ADR-19](../adr/19-language-server-packaging.md). The user-facing guide is
[manual ch. 9](../manual/09-editor-integration.md). A change to the behaviour below updates this page in the
same pull request.

The keywords MUST, MUST NOT, SHOULD and MAY are used as in [RFC 2119](https://www.rfc-editor.org/rfc/rfc2119).
"The server" is a `rigor lsp` process.

## Positions

The server declares `positionEncoding: "utf-16"`. Every `character` it sends — in a published diagnostic, a hover
range, a document symbol, a selection range, an inlay hint, a text edit — MUST count UTF-16 code units, and every
`character` it reads in a request MUST be read as UTF-16 code units. Rigor's own columns stay byte columns; the
server converts at the boundary with one conversion (`LineIndex`).

- A position MUST be converted against the text its column was computed from: a published diagnostic against the
  bytes its analysis read, never a buffer edited since. A buffer the client sent is UTF-8 whatever its magic comment
  says. A whole-project round read the file from disk, so its diagnostics are converted against the disk bytes as
  the client decoded them: in the encoding the file's magic comment declares (a declared `Shift_JIS` read as cp932,
  as clients read it) only when that decoding has the client's lines at the same UTF-16 lengths, line endings
  aside, and as UTF-8 otherwise. A leading UTF-8 byte order mark on disk, which Prism counts in line
  1's columns and a client does not show, counts zero units.
- A line ends at `\n`, as Prism counts lines; a `\r` before it is not part of the line.
- A column past the end of its line MUST clamp to the line's end, and one inside a character rounds down to the
  character's start; neither raises. A maximal subpart of bytes not valid in the text's encoding counts one unit, as
  `String#scrub` and a decoding client replace it.
- A diagnostic is a point: its range starts and ends at its position.

`rigor check` keeps printing byte columns. The VS Code extension's check task converts them against the file as
it is on disk when the run ends, by the same rules, taking an open document's text as the client's; a contributed
problem matcher cannot convert.

## Request order and cancellation

The server handles messages one at a time, in the order it read them. It reads ahead while a request runs, so it
knows the messages queued behind that request (#3493).

- Every request MUST get exactly one response, and a notification none. Notifications (`didOpen`, `didChange`,
  `didSave`, `didClose`, `workspace/didChangeConfiguration`, …) MUST be handled, in the order read; none is
  dropped or moved.
- A `$/cancelRequest` for a request still queued MUST keep that request from running; the request is answered with
  `RequestCancelled` (-32800) when the server reaches it. A cancel for a request already running, already answered
  or never received changes nothing: a running request is not interrupted. `initialize` and `shutdown` are never
  cancelled.
- A position request — `hover`, `inlayHint`, `codeAction`, `signatureHelp`, `completion`, `documentSymbol`,
  `selectionRange`, `definition`, `prepareRename`, `rename` — with a `didChange` for its document read after it MUST NOT be answered against any text but
  the version the client asked about. The server answers it with `ContentModified` (-32801) without running it, and
  then applies the `didChange`.
- A project request — `references` — reads every file that spells the name, so a `didChange` for *any* document
  read after it answers it with `ContentModified` the same way ([ADR-136](../adr/136-references-and-rename.md)
  WD7). `prepareRename` and `rename` keep the position request's rule while they rename locals only: their answer
  reads one buffer.
- Both answers apply once the server is initialized. Before `initialize` and after `shutdown`, a request gets the
  state error it got before.
- A `$/cancelRequest` is consumed only as a notification whose `params` is an object with an Integer or String
  `id`. Any other `$/cancelRequest` is handled as before: sent with an `id`, it is answered `MethodNotFound`
  (-32601). A request or `didChange` whose `params.textDocument` is not an object withholds nothing; it is
  answered as § "Malformed input" says.

*Implementation:* `Rigor::LanguageServer::Loop`. *Pinned:* `spec/rigor/language_server/loop_spec.rb` § "queued
requests" (and its "a project request").

## Malformed input

A malformed message MUST NOT end the session (#3521). Each shape below is answered, or dropped with a log line on
STDERR, and the server goes on reading:

- **Framing.** A header line ends in `\r\n` or in a bare `\n`; both are read the same way. A line is a
  `Content-Length` header only as a whole line, with the name compared without regard to case, so
  `X-Content-Length: 3` is not one. When a block names it more than once, the last one counts. The body is read in
  chunks, so the memory the server takes follows the bytes that arrive, not the length a header claims.
- A header block with no `Content-Length` is answered with `ParseError` (-32700) and `id: null`. The bytes up to the
  next header are a body sent without a length. They, or the last bytes of a body shorter than its `Content-Length`,
  end up as a prefix of the next header block's first line, so the first line of every block is read from its last
  `Content-Length:`, and the stream resynchronises there. A body longer than its `Content-Length` eats the next
  header, and the frame it belonged to is lost.
- A framed body that is not valid JSON is answered with `ParseError` (-32700) and `id: null`, in its place among the
  messages read around it.
- A body that is valid JSON but not an object (an array, which is how JSON-RPC spells a batch LSP does not use, or a
  scalar) is answered with `InvalidRequest` (-32600) and `id: null`.
- An object that has no `method` and is not a response (no `result` and no `error`), such as `{}` or `{"id": 5}`, is
  answered with `InvalidRequest` (-32600), under its `id` when that is an Integer or a String and under `id: null`
  otherwise. A message whose `id` is an object or an array is answered the same way, under `id: null`. A response
  (`result` or `error` without `method`) is never answered, whatever its `id`.
- A request whose `params`, or a member the method reads (`textDocument`, `position`, `uri`, …), is not an object or
  is missing is answered with `InvalidParams` (-32602). The same notification is logged and dropped.
- A `didChange` the server cannot apply once its `textDocument.uri` is known — `contentChanges` missing, not an
  array, or holding an entry it cannot read; `textDocument.version` missing; or any exception while applying it —
  leaves the held text as it was and MUST mark the document desynchronised, as an unappliable range edit does, and
  publish its empty diagnostic set. Only a full-text change or a re-open clears the mark: a range edit applied while
  it stands keeps it, because it splices text that was already wrong.
- Any other `StandardError` a handler or provider raises — a member that is an object of the wrong type, such as a
  completion `context` sent as a String, or a defect in the server — answers the request with `InternalError`
  (-32603), or drops the notification, and is logged with the method and the top of its backtrace. Only the dispatch
  is covered: an exception that is not a `StandardError` (a signal, `exit`) still ends the process, and so does a
  failure to write the response. `exit`, `shutdown`, `RequestCancelled` and `ContentModified` answer as above.
- End of input inside a header block or a body ends the session as end of input does, after a log line, with no
  stack trace. `rigor lsp` then exits with the server's exit code, `0` when the client never sent `exit`. Whatever
  ends the reader, the loop is told: an exception the reader raises, of any class, is raised after the messages read
  before it are handled, and the server never waits on a reader that has stopped.

The member checks stop at the object structure: a `uri` that is not a String, or a `line` that is not an Integer, is
passed to the provider, which answers it, or raises and is answered with `InternalError`.

*Implementation:* `Rigor::LanguageServer::FrameReader`, `Loop` (`#reject`, `#dispatch`), and `Server#param`. *Pinned:*
`spec/rigor/language_server/frame_reader_spec.rb`, `spec/rigor/language_server/loop_spec.rb` § "malformed input".

## The request scope

A request that types its buffer — `hover`, `inlayHint`, `codeAction`, `signatureHelp`, `completion`,
`definition`, whose local lane types nothing but whose later lanes do, and `references`, which types every file that
spells the name — runs inside a request scope: the file-digest and def-node resolver run scopes `rigor check` types in (#3493).

- Inside the scope a file that a discovery handle names MUST be parsed at most once per request, as it is once per
  `rigor check` run.
- The scope MUST NOT outlive its request. It is opened when the server dispatches the request and closed when the
  request returns or raises, and the thread's run-scoped slots are released then. No run-scoped digest, stat or
  resolver memo is reused from one request to the next. What a request may reuse from an earlier one is the
  position-index cache's (§ "The position-index cache"), which holds no run of its own: its slots, and the
  `WorldWatch`'s stat record of each configured file, which every request revalidates against the file's current
  stat before it trusts the recorded digest. No parse is reused across buffer versions.
- A request MUST answer what `rigor check` answers for the same code. It differs from the answer it gave with no
  scope only where the resolver rehydrates a def's recorded `Module.nesting`: a def in a compact `class Outer::Flat`
  body no longer reads `Outer`'s constants, as Ruby does not. Elsewhere the scope changes how often a file is parsed,
  not the answer.
- The scope carries the configuration's `cache.validation` mode: with `digest`, every freshness check inside the
  request re-hashes.
- A request the server withholds (`RequestCancelled`, `ContentModified`) is not dispatched, so it opens no scope.

*Implementation:* `Rigor::LanguageServer::RequestScope`, entered from `Server#dispatch`. *Pinned:*
`spec/rigor/language_server/request_scope_spec.rb`.

## The position-index cache

The server keeps, per open document, the parse of the document's current buffer and the scope index typed over it
([ADR-134](../adr/134-read-ledger.md) WD7, tier 1). A position request reads both through the project context:
`parse_for(path, entry)` for the parse, `with_scope_index(path, entry)` for the index.

- **Criterion.** A request served from the cache MUST answer what the same request answers with nothing cached,
  under [ADR-87](../adr/87-null-build-floor.md)'s stat premise.
- **The slot is found by the buffer entry's identity.** The buffer table makes a new entry for every `didOpen` and
  `didChange`, so a slot never serves another version of its document. No key is assembled from a URI, a version
  or the context's generation.
- **The index is served only under the world token it was built under.** The token
  (`ProjectContext#world_token`, a `WorldToken`) is what an uncached position request reads of the project now:
  the `Environment` and the project scan, compared by identity; the configuration's content, its `effects:`
  identity and its effects mode (§ "Effects in the editor"); and the content digest of every configured file, in fold order. Equal tokens mean those inputs are
  the same and nothing more. The token is not a freshness check for an answer kept under it: a file a plugin
  read while a position was typed is in the slot's receipt, not in the token, and a consumer that keeps an answer
  of its own holds its own record of such reads. A consumer MUST compare tokens and MUST NOT assemble a key of
  its own. The token says nothing about open buffers: an unsaved buffer other than the request's own is not an
  input of a request ([ADR-124](../adr/124-editor-publish-cross-file-discovery.md) WD2), and reaches the world
  only when it moves the required-feature set, which rebuilds the environment.
- **The world is revalidated before the token is read.** The token compares the environment and the project scan
  by identity, so an input they were built from and that is no member of the token MUST be checked against the
  disk first ([#3634](https://github.com/rigortype/rigor/issues/3634)): the configured files are listed again, so
  a file added under a configured path or removed from one is seen; the project's signature files are listed
  again and each is validated under the stat tier; and every row a loaded plugin's `Plugin::IoBoundary` holds (a
  file it read or probed, a directory it listed) is validated as `rigor check` validates it. When any of them
  moved, the world is reset and rebuilt, so the token read next is a new token. The check runs once per request
  scope, at the first of the token read and the seeded scope of a request that types without the cache
  (`ProjectContext#fold_view_for`), and needs no `workspace/didChangeWatchedFiles`. Only a part of the world that
  is already built is checked. A plugin that reads a file outside its boundary is not covered, as it is not for
  `rigor check`'s caches.
- **A listing is taken again only when a directory under its root moved.** With each listing that agreed (the
  configured paths, the signature roots, a plugin row over `**/` and one name pattern) the server holds the
  inode, modification time and change time of every directory the listing entered, taken before the listing. An
  entry added to a directory, removed from it or renamed in it moves the directory's times, so while every held
  tuple stands the names are the ones listed and no directory is read. A held tuple MUST NOT be trusted unless
  the directory's modification time and change time both lie at least one whole second before the second the
  tuples were taken in: a later change need not move a timestamp the filesystem keeps to one or two seconds, or
  to a tick coarser than the clock ([#1586](https://github.com/rigortype/rigor/issues/1586)), and a tool that
  restores a modification time leaves only the change time to show its write. Otherwise the listing is taken
  again. Under
  `cache.validation: digest` no tuple is trusted. The tuples say nothing about a file's bytes: every signature
  file, every file a plugin read and every file a plugin's `:stat` row listed is still validated by its own
  stat on every request. A plugin row of any other pattern is validated in full on every request.
- **Freshness is the stat tier.** Each configured file's digest is held as an ADR-87 stat pack, taken inside the
  request scope, so its recording instant is the request's start. An unmoved, settled tuple is one `File::Stat`;
  a moved or racy tuple re-hashes that file; `cache.validation: digest` re-hashes every file on every request.
  Until [#1586](https://github.com/rigortype/rigor/issues/1586) is fixed, every file is also re-hashed while each
  configured file's mtime is a whole second.
- **The receipt is coarse.** A moved token is a miss and the index is rebuilt; there is no world diff and no row
  test. Besides the token, the receipt holds the rows of every plugin read made through `Plugin::IoBoundary` while
  the index was built and while any later request typed against it: one row per file and comparator, or per
  listing, the earliest, so the receipt does not grow with the number of requests. A stale row is a miss.
- **A cached index is built and read only inside a request scope.** A call made outside one builds the index for
  that call and keeps nothing.
- **Retention.** One slot per open document, for its current buffer only. A slot MUST be dropped when its document
  closes and when a change supersedes its buffer, and the cache holds slots for at most
  `PositionIndexCache::MAX_ENTRIES` documents, the least recently used going first. The first request under a new
  token drops every index built under another, and a world reset (`ProjectContext#invalidate!`, the save round's
  rebaseline, the revalidation above) drops every index, with the tokens that hold the old environment; the parses stay.
- **The cache is single-threaded.** Its slots and the `WorldWatch` are read and written by the thread that
  dispatches requests and by no other, and they take no lock. A world reset may run on the save round's thread, so
  it MUST NOT touch them: it moves an epoch, and the dispatch thread applies it at its next entry into the cache
  (a buffer open, change, save or close, or a request that reads a parse or an index). An idle server therefore
  keeps the old world's indexes alive until that entry.
- **The world is built once per epoch, and a build a reset overtook installs nothing**
  ([#3731](https://github.com/rigortype/rigor/issues/3731), [#3730](https://github.com/rigortype/rigor/issues/3730)).
  The world is what the project context builds lazily and a reset drops: the environment with its required
  features and signature records, the project scan, the world key, the configured files' listing, real paths and
  discovery bundles, the required-feature scans and the save round's incremental session; and the cache store,
  which only a save round's reset drops. The dispatch thread, a per-buffer publish and the save round each read it.
  The epoch moves with every reset (`ProjectContext#invalidate!`, the save round's rebaseline, the revalidation
  above) and with every save round that reloads a configuration whose content moved (`Configuration#to_h`, its
  `effects:` identity and its effects mode), whether or not a world was built from the old one. A field is built
  by its first reader; a reader that finds it being built under the current epoch MUST wait for that build rather
  than start another. A build that started under an earlier epoch MUST NOT install what it built, and its reader
  reads the field from the world that replaced it, so a build that read the old `.rigor.yml` cannot outlive the
  save round that dropped its world. A build under an earlier epoch, or one whose thread is gone (a forked child
  inherits no other thread), is not waited for. Fields one build produces together (the environment, its features
  and its records) are installed together or not at all. The world key is taken before anything else a world
  reads, so it names no input newer than one the world read.
- The discovery fold's refreshed bundles replace the ones the context holds, so a file whose bytes moved on disk
  is re-walked by one fold. The buffer's own file keeps the bundle held for its bytes on disk.
- `hover`, `inlayHint`, `completion` and `signatureHelp` read the index. `completion` and `signatureHelp` read it
  for the buffer as it stands; a buffer they parse with a sentinel spliced in is not the buffer, and is typed
  for that request alone. `definition` reads the parse, and its typed lane the index (§ "The typed lane").
  `documentSymbol`, `selectionRange` and `foldingRange` read the parse. `rename` parses the buffer's bytes as
  binary with no file path, which is not this parse, and reads neither.
- The index carries the discovery fold its scope was seeded from (`PositionIndex#fold`: tables, per-file bundles,
  compact-header renames), so a reader of sites served from the cache reads the project the scope describes and
  does not fold again.

*Implementation:* `Rigor::LanguageServer::PositionIndexCache`, `WorldWatch` and `WorldToken`, reached through
`ProjectContext`; the revalidation is `WorldWatch::Inputs` and `WorldWatch::TreeSurvey`; the epoch is
`WorldEpoch`. *Pinned:* `spec/rigor/language_server/position_index_cache_spec.rb`; the revalidation in
`spec/rigor/language_server/world_revalidation_spec.rb`; the epoch in `spec/rigor/language_server/world_epoch_spec.rb`
and `spec/rigor/language_server/project_context_spec.rb` § "world builds racing a reset".

## Effects in the editor

The server analyses with `Configuration#for_editor`: the project's configuration with effect collection off unless its
`effects:` block writes `lsp: true` ([ADR-103](../adr/103-effect-labels.md) WD16 item 4). Effects being on, by a
written block or by the default an absent key reads as (since v0.5.0), MUST NOT make a buffer publish collect effects
when `lsp:` is not `true`. The configuration a later save round re-reads goes through the same method. The written block is kept on
the editor configuration, so `effects_written?` still answers for the project. `effects.lsp` is not part of the effects
cache identity or the snapshot's `config_digest`: it decides where collection runs, not what a summary means. So beside that digest, every editor key that stands for "the same configuration" (the
whole-project round's re-baseline key and the position-index world token) also carries `Configuration#effects_mode`:
whether the editor collects, and whether `for_editor` dropped collection the project has on. An edit of `effects.lsp`
alone, or between `effects: false` and a block the editor drops, therefore re-baselines. Under such an editor
configuration the editor prints no `effect.*` diagnostic: the envelope pass does not run.

*Implementation:* `Rigor::Configuration#for_editor`, applied in `Rigor::LanguageServer::ProjectContext`. *Pinned:*
`spec/rigor/language_server/project_context_effects_spec.rb`, and the re-baseline and world-token examples in
`project_context_spec.rb` and `position_index_cache_spec.rb`.

## Editor settings

Editor settings are a client's personal presentation preferences. They are not project configuration:
`.rigor.yml` is shared by a team, and these are not.

### Scope

An editor setting MUST change only what the server presents, never what it analyses. The same file MUST get
the same diagnostics from the analysis in every editor, and `rigor check` stays the truth. So an editor
setting MUST NOT enter the analysis configuration, any cache key, or the inputs of an analysis run; it acts
only on what is sent after the analysis.

### Where they come from

The server reads one section, `rigor`:

- from `initializationOptions` in the `initialize` request, so the first publish already honours it;
- from `settings` in each `workspace/didChangeConfiguration` notification. The section it carries replaces
  the previous one whole: a key it leaves out returns to its default. `settings: null` carries no settings
  and leaves the current ones as they are.

A client that pushes `workspace/didChangeConfiguration` MUST carry the `rigor` section there too, not only in
`initializationOptions`: a push without it is an empty section, which resets what `initializationOptions`
set (Eglot, for one, sends `{}` on connect).

Each payload MAY be `{ "rigor": { ... } }` (what the VS Code extension sends, in both places) or the section
on its own. `{}` and `{ "rigor": {} }` are an explicit empty section and give the defaults; `null` and
`{ "rigor": null }` carry no section and leave the current settings. A `didChangeConfiguration` sent before
`initialize` is refused as every pre-initialization method is and applies nothing.

After a `didChangeConfiguration` the server re-publishes every open document under the new settings; no
restart is needed. The notification also invalidates the project context, as it did before editor settings
existed.

### Accepted keys

| Key | Type | Default | Effect |
| --- | --- | --- | --- |
| `diagnostics.minimumSeverity` | `"error"`, `"warning"`, `"info"` or `"hint"` | `"hint"` | A published diagnostic whose LSP severity is less severe than this is left out. A publish whose diagnostics are all left out MUST still be sent, with an empty list, so the markers already shown are cleared. |
| `inlayHints` | object of kind name to Boolean | `{}` | Switches each [inlay-hint kind](#inlay-hints) on or off; a kind left out takes its default (on). A kind name the server does not define is kept, without a log line. |

There is no hover-verbosity key: the hover has one form, so there is nothing for such a key to switch.

### What is not applied

A key outside the table, or a value of the wrong type, MUST be ignored and logged, and MUST NOT produce an
error response. Ignored means the current value stands: a `settings` payload or `rigor` section that is not an
object keeps the current settings whole, and a wrong value for one key keeps that key's current value (for an
`inlayHints` kind, the kind's current value, or no entry). The keys beside it still apply. *Implementation:*
the log is one line on the server's STDERR (`rigor-lsp: ignoring ...`), which the `--log` wire log captures
and editors show in their server output.

### Precedence over the project

A project may switch an editor feature off, and the editor setting cannot switch it back on; an editor may
switch off what the project leaves on. The merge is `Rigor::LanguageServer::EditorSettings.effective`, which
takes the project's switches as input. The project's switches are `.rigor.yml`'s `lsp.inlay_hints` (one Boolean
per kind, snake-cased: `variable_types`, `block_parameter_types`, `return_types`, `parameter_names`); `false`
switches the kind off, `true` (the default) leaves it to the editor. The server reads them from the configuration
as last loaded on every inlay-hint request, so a `.rigor.yml` change applies once a save round re-reads it, and the
client is then asked to refresh its hints (§ "Inlay hints").

The editor settings the server keeps, and that an ignored value falls back to, are the editor's input before
this merge, never the merged result: when the project stops switching a kind off, the kind is back as the
editor last set it. *Pinned:* `spec/rigor/language_server/server_spec.rb` § "inlay hints".

## Inlay hints

`textDocument/inlayHint` (#2727) shows what Rigor infers. A hint is a claim about the program, so each kind
below names when it is withheld; a withheld hint is never replaced by a weaker one.

The server MUST answer on the open buffer's current text with the project context hover uses, and MUST return
only the hints whose position lies inside the request's `range` (both ends included). It MUST return an empty
list, not an error, for a buffer that is not open, is out of sync with the editor, or has a syntax error, and
for a request whose kinds are all switched off. Positions are UTF-16 code units, as everywhere in the server.

Every type hint MUST NOT be emitted when the type is `Dynamic` (`untyped`) or carries a `Dynamic` anywhere: as a
union member, as a type argument, or as a generic whose arguments the engine does not know. Nor for `top` or
`bot`. A hint never reads `untyped`. A type label MUST NOT hide that the value can be `nil`. A union with more
than three members besides `nil` is shortened to its first three, a `| …`, and a last `| nil` when `nil` is a member
(`"4" | "7" | "e" | … | nil`); a return label is shortened the same way. A label longer than 100 characters is cut
with a `…`, keeping a trailing `?`, `| nil` or `| nil)`; `nil` is moved last first when the cut would otherwise drop
it. Within those limits a label is what hover writes.

Inside the body of a `while`, `until` or `for` loop, or of a block or lambda, at any depth, a `variableTypes` or
`blockParameterTypes` hint MUST NOT be emitted when the type pins values: a literal (including `nil`), a bounded
integer or float range, or a type carrying one as a union member, element or type argument. The engine's answer
for a local carried around a loop can name only the values the first iterations reach (#1220, #2925), so a
value-precise type there can be wrong; a class type (`Integer`, `String`, `Array[String]`) is still shown. No
wider type is substituted.

Two loop shapes withhold more:

- After a `for` loop, in the rest of its local scope (a `def` body, or a class, module or file body), a
  `variableTypes` hint MUST NOT be emitted for a value-precise type, and a `def` whose body contains a `for`
  MUST NOT get a value-precise `returnTypes` hint. The engine does not iterate a `for` body's rebinds to a fixpoint
  (#3343), so what a local holds after the loop can be only the first iterations' values.
- Inside a `loop do … end` / `loop { … }` block on the implicit receiver (`Kernel#loop`), at any depth, no
  `variableTypes` or `blockParameterTypes` hint MUST be emitted, class types included: the engine types that block
  without its back edge (#2925), so `x = ENV.fetch("A"); loop do px = x; x = nil; break unless px end` would show
  `px: String` where the second pass holds `nil`.

*Known limit:* a class type a block rebinds to a different class is still shown wrong (#1220):
`x = 0; ([1] * 11).each { x = x == 10 ? :done : x + 1 }; res = x` shows `res: Integer`, and `res` is `:done`. Only
withholding every local a block writes would catch it.

| Kind | Where | Label | Withheld when |
| --- | --- | --- | --- |
| `variableTypes` | After a local variable's name where the local is first bound in its scope (a `def`, `class`, `module` or the file; a block sees the enclosing locals) | `: T`, `T` as hover and `rigor type-of` describe the assignment | The right-hand side is a literal (number, string, symbol, regexp, `true` / `false` / `nil`, array, hash, range, lambda) or `X.new` on a constant, a copy of either through unary `+` / `-` or `.dup` (`+''`, `[].dup`), or one of these at the end of a chained assignment (`a = @a = []`); the local is reassigned, op-assigned (`x += 1`, `x \|\|= y`) or bound by a multiple assignment, `rescue => e`, a `for` loop or a pattern. |
| `blockParameterTypes` | After a block's required or optional parameter | `: T`, the parameter's type at block entry, as a read of it there describes it | Numbered parameters and `it`, which have no place to put a hint. |
| `returnTypes` | After a `def`'s parameter list (or its name, when it has none) | `-> T`, the return `rigor sig-gen` would write: the same inferred type, elaborated and erased to RBS and parenthesised as a union | The `def` is declared: an RBS signature for the method on its class (its own or inherited), or an rbs-inline annotation (`#:` or `# @rbs`) in the comment block right above it or on its line. A top-level `def`, a `def` on an object other than `self`, and `initialize`. |
| `parameterNames` | Before a positional argument | `name:` | The call has fewer than two positional arguments; it has a splat or `...`; the argument is a local or method call spelled as the parameter; the receiver's type does not name one class whose RBS declares the method (a `Dynamic` or union receiver); the overloads that take that many positional arguments disagree on the name, name none, or bind the argument to a rest; the call is `send`, `public_send` or `__send__`, or a method not called by name: `[]`, `[]=`, an attribute writer or an operator. Keyword and block arguments never get a hint. |

Each kind defaults on (#3493). The requests an editor sends on its own (on open, after an edit, on scroll) are
answered from the position-index cache while the buffer and the world are unchanged (§ "The position-index cache"),
so only the first request after a change types the file; a request the client cancelled, or whose document a queued
`didChange` changed, is answered without running (§ "Request order and cancellation"). An editor switches a kind
off with the `inlayHints` setting; a project switches one off with `lsp.inlay_hints` (§ "Precedence over the
project"). *Pinned:* `spec/rigor/language_server/inlay_hint_provider_spec.rb` § "switches every kind on by
default".

A client keeps the hints it was last given until it asks again. The server MUST therefore send
`workspace/inlayHint/refresh` (#3493) to a client that advertised `workspace.inlayHint.refreshSupport` when the kinds
in force change: the set of kinds the editor's settings, merged with the project's switches, turn on. It compares
that set after each `workspace/didChangeConfiguration` and after each save round re-reads `.rigor.yml`, against
the set it last recorded, and sends one request per change. It sends none at `initialize`, none for a push or a
reload that leaves the set as it was (an editor switching on a kind the project holds off included), none to a
client without the capability, and none after the `shutdown` response: a request a save round is already sending
when `shutdown` arrives goes out before that response. The client's response is not read. A save round that fails to
send the request (the client closed its end) logs the error and still publishes its diagnostics. *Implementation:*
`Rigor::LanguageServer::InlayHintRefresh`. *Pinned:* `spec/rigor/language_server/inlay_hint_refresh_spec.rb`.

*Implementation:* `Rigor::LanguageServer::InlayHintProvider`; the return type is `Rigor::SigGen::InferredReturn`,
which `rigor sig-gen` also calls. The hint spells it with the bare RBS erasure, without sig-gen's alias folding
and `::` qualification. *Pinned:* `spec/rigor/language_server/inlay_hint_provider_spec.rb`.

## Code actions

`textDocument/codeAction` (#2728) offers actions that do not change what the program does: suppressing a diagnostic,
opening a rule's documentation, and writing a method's inferred signature to `sig/`. The first two are of kind
`quickfix`, the third of kind `refactor.rewrite`; a request whose `context.only` names no kind an action's kind falls
under gets none of that kind. The server reads the client's diagnostics from `context.diagnostics` and offers the
quick fixes only on those with `source: "rigor"` and a string `code`.

A diagnostic's `code` is its qualified rule id (`Diagnostic#qualified_rule`): a plugin's row reads
`plugin.<id>.<rule>`, as every other output format and a suppression marker spell it.

### Suppression

A suppression action is an edit. It MUST be a `WorkspaceEdit` of one versioned `TextDocumentEdit` against the buffer
version the diagnostics were computed from, so a client refuses it once the buffer has moved on. The server MUST NOT
offer one when the buffer's current version is not the version of the diagnostics it last published for the file, nor
to a client that does not declare `workspace.workspaceEdit.documentChanges`, nor for a buffer that is not a `.rb` file
or does not parse.

Only a diagnostic an in-source marker reaches gets one: a built-in check rule, a `pre-eval.*` row, or a plugin's
qualified `plugin.<id>.<rule>`. A run-level row (`plugin_loader.*`, `rbs.coverage.*`, …) answers only to `disable:`
and the baseline, and gets none. The markers are those of [manual ch. 4 § "Suppressing a
diagnostic"](../manual/04-diagnostics.md#suppressing-a-diagnostic); the server never writes `disable-next-line`.

| Action | Title | Edit |
| --- | --- | --- |
| On the line | `Suppress <rule> on this line` | On the diagnostic's start line, the line the engine matches it on. A line without a comment gets `  # rigor:disable <rule>` at its end (one space less after trailing whitespace), before its `\n` or `\r\n`. A line whose comment is a `# rigor:disable` marker gets ` <rule>` after the marker's last rule token, or `, <rule>` when its list is comma-separated, so a line never carries two markers. |
| In the file | `Suppress <rule> in this file` | When the file has a `# rigor:disable-file` comment, the rule is added to the first one as on a line. Otherwise a new line `# rigor:disable-file <rule>` is inserted after a leading BOM (U+FEFF), the shebang and the magic comments that open the file (`# frozen_string_literal:`, `# encoding:`, `# -*- coding: … -*-`, `# typed:`, …), so an encoding comment stays where Ruby reads it. Its line ending is the file's first one (`\r\n` or `\n`); when that header is the whole file and its last line has no newline, the marker goes on a new last line. |

One line action is offered per line and rule, and one file action per rule. A marker that already lists the rule gets
no action.

The line action MUST NOT be offered, and the file action still is, where a comment at the end of the line would not be
honoured or would change the program:

- the line ends inside a literal: a heredoc body, a string, regexp, `%w` / `%i` list or symbol that continues on the
  next line (the end of the line is not a newline Prism reads as one, `NEWLINE` or `IGNORED_NEWLINE`), and likewise
  a `\`-continued line and a line in a `=begin` / `=end` block;
- the line is `__END__` or after it;
- the line already ends in a comment that is not a `# rigor:disable` marker (`foo # note`, `x #: Integer`, a
  `# rigor:disable-file` or `# rigor:disable-next-line` comment). A marker is honoured only as the first thing in its
  comment, so one appended to `foo # note` suppresses nothing; one put before the note would take the first place
  other readers of that comment need (an rbs-inline `#:` annotation, which Rigor reads too, or a `# rubocop:`
  directive).

A heredoc's opening line is not inside it and takes the line action. Positions are UTF-16 code units.

*Acceptance:* applying an action and checking the edited buffer drops that diagnostic and adds no `suppression.*`
diagnostic. *Pinned:* `spec/rigor/language_server/code_action_provider_spec.rb` (the round trip through the check) and
`spec/rigor/language_server/suppression_edits_spec.rb` (the inserted text).

### Rule documentation

For a diagnostic whose rule has a documentation URL (`Analysis::RuleCatalog.documentation_url`: the built-in rules),
the server offers `Open the documentation for <rule>`, a command action running `rigor.server.openRuleDocumentation`
with the rule id as its one argument. The server advertises that command in `executeCommandProvider`.

`workspace/executeCommand` for it returns `null` and sends the client `window/showDocument` with the URL and
`external: true` when the client declares `window.showDocument.support`, else a `window/showMessage` (Info) naming the
URL. An unknown command, or a rule with no documentation, gets an `InvalidParams` error. The client's answer to
`window/showDocument` is read and dropped; the server answers no response.

A client that runs one server per folder registers each advertised command once and sends it to the server owning the
active editor; two servers advertising the same command MUST NOT make the second fail to start. The VS Code extension
does so (`editors/vscode/src/serverCommands.ts`).

*Implementation:* `Rigor::LanguageServer::CodeActionProvider` and `SuppressionEdits`. *Pinned:*
`spec/rigor/language_server/server_spec.rb` § "code actions".

### Writing the inferred signature

For a `def` that nothing declares, the server offers `Write the inferred signature of <Class>#<method> to <target>`
(`<Class>.<method>` for a singleton method; `<target>` relative to the server's working directory), of kind
`refactor.rewrite`. Its edit writes the method's line exactly as `rigor sig-gen` writes it, into the file and the place
`rigor sig-gen --write` would. The server MUST NOT render RBS of its own: the line is the `SigGen::Generator`'s candidate
for the method from a run over the one source file (`rigor sig-gen <file>` with the default options and the project's
configuration), and the target text is the `SigGen::Writer`'s dry-run merge of that one candidate.

**Where it is offered.** Every `def` on a line the request's `range` touches is considered, and gets an action when all
of these hold:

- the `def` is on `self` or has no receiver, and is not an instance `initialize`;
- it has no rbs-inline annotation (`#:` or `# @rbs`) on its line or in the comment block right above it;
- sig-gen classifies the method `new-method` (no RBS declaration on its class or an ancestor, which is the test the
  `returnTypes` inlay hint uses) and writes it with no annotation line. A method sig-gen does not emit (private or
  protected, a return that types as `untyped`, a top-level `def`, a `def` in a block whose receiver it cannot name)
  gets none. Inside `Struct.new do` the action follows sig-gen, which declares the layout's class;
  inside `Class.new do` it writes nothing, and neither does the action.

None is offered when:

- the request's `context.only` is absent or names neither `refactor` nor `refactor.rewrite`. Every request types the
  whole file (seconds on a large one) on the server's loop, and a request without `only` is the quick-fix menu (VS
  Code's Ctrl+.), where a user who wants a suppression would wait behind it. The action lives in the Refactor menu
  (VS Code's Ctrl+Shift+R sends `only: ["refactor"]`). No typing happens for such a request;
- the request's `context.triggerKind` is `2` (`Automatic`): a refactor request the client made on its own;
- the buffer's current version is not the version of the diagnostics last published for it, the buffer's bytes differ
  from the file on disk (sig-gen reads the file), or the buffer does not parse;
- the project's configuration writes an `effects:` block (`Configuration#effects_written?`), where sig-gen would add
  effect annotations from a whole-project check;
- the client does not declare `workspace.workspaceEdit.documentChanges` and `workspace.workspaceEdit.changeAnnotationSupport`.

**The target.** The writer's merge of the one candidate decides it. When the target file does not exist, the edit is a
`CreateFile` (`overwrite: false`, `ignoreIfExists: false`) and one insertion of the whole file at its start; a client
whose `workspace.workspaceEdit.resourceOperations` lacks `create` gets no action. When it exists, the edit is one
insertion of the merged text's new lines at the start of the line the merge inserts before. The action is withheld when
the merge would refuse the file (it is not valid UTF-8 or does not parse as RBS), would leave it unchanged (the class
already declares the method), or would change anything but that insertion (a replaced member, a repaired generic
header, a moved declaration). A target file open in the editor is edited against its open version, and no action is
offered while its buffer differs from the file on disk; one that is not open is edited with `version: null`. The
inserted text takes the target file's line ending (`\r\n` when its first line ends so), which the writer itself does
not.

A class shell the writer would add beside the method is kept only when the method needs it: a class the method's class
descends from (so its header resolves) or a class the line names. `rigor sig-gen --write` writes every shell of the
file wherever any of its methods lands; the action writes one method.

**Preview.** Every edit (the `CreateFile` and each text edit) carries the change annotation `rigor.writeSignature`,
labelled `Write the inferred signature`, with `needsConfirmation: true` and the method's line as its description, so the
client shows the edit before applying it.

*Acceptance:* the inserted line equals the line `rigor sig-gen --print <file>` prints for the method, and with the edit
written, `rigor check` on the project reports no diagnostic it did not report before and `rbs validate` accepts `sig/`.

*Cost:* every request runs the generator afresh, so the line reflects the other source files and `sig/` as they are on
disk now; nothing is kept between requests. The run reuses the warm context's discovery tables when the file is a
configured project file (they re-walk any file whose bytes moved), and builds the sig-gen environment for the file
(`ProjectEnvironment.build`, as `rigor sig-gen` does) per request: the context's own environment is built from other
inputs (no `source_files:`, the project scan's synthetic-method and dependency-source indexes).

*Implementation:* `Rigor::LanguageServer::SignatureAction` and `TextInsertion`. *Pinned:*
`spec/rigor/language_server/signature_action_spec.rb`, and § "the signature action" of
`spec/rigor/language_server/code_action_provider_spec.rb`.

## Definition

`textDocument/definition` (#143) answers every location the server can stand behind for what is under the cursor,
or `null`. A client cannot tell a guessed location from a resolved one, so a single wrong location is the worst
answer, a list is better, and `null` is better than a list that leaves a candidate out.

The server declares `definitionProvider`. As of this writing it answers locals, parameters and block parameters
(§ "Locals"), the targets of the syntactic lane (§ "The syntactic lane"): a constant naming a project class or
module, a `class` / `module` header, a `def`'s name, and an implicit-self call written in a `def` and outside every
block; and the targets of the typed lane (§ "The typed lane"): every other call's name. No RBS site and no member
site is read yet, so a set that needs one answers `rbs_site_unavailable` or `site_unrecoverable`. This section binds the slices that are still to land too;
the decisions and their reasons are [ADR-119](../adr/119-discovery-fact-certainty.md) § "Amendment 2026-12-02",
which quotes the maintainer's three rulings: a projection over the request's fold and def handles, not a standing
index; an answer on a candidate set that is not closed, under the rules below; no cap on a list.

### The answer

- The answer MUST be `LocationLink[]` when the client declares `textDocument.definition.linkSupport`, else
  `Location[]`. A refusal MUST be `null`.
- An answer MUST hold every site of every candidate. The server MUST NOT answer part of a candidate set, MUST NOT
  choose among candidates, and MUST NOT cap a list. Order is presentation: path, then offset; for a class or
  module, headers with a superclass clause first.
- A candidate set that carries a taint MUST NOT be answered as its first hit alone (the maintainer's ruling of
  2026-12-04 on [#3662](https://github.com/rigortype/rigor/pull/3662)). A taint says the tables may not hold what
  Ruby calls, so the answer is every plausible candidate, which a client shows as a list to pick from: beside the
  set's own candidates, every project entry of the chain that records the name, and every project module off the
  chain whose instance side records it. Where the project holds no second candidate the answer is the one
  location. A set with no taint is answered as the rules below say.
- The server MUST answer whether or not the candidate set is closed. As the slices land,
  `Reflection.method_definers` reports two verdicts: `known?`, ADR-119's `Known`, and `closed?`, which is
  `known?` with no taint (an unknown-mixins mark, a mixin hook on the chain, a removal, an object extension) and
  no block or unattributed `def` of the name. The provider answers on neither alone; `closed?` is what a feature
  that edits reads.
- A provider that reads sites takes them from the fold its scope was seeded from: `ProjectContext#fold_view_for`
  answers the seeded scope and that fold (tables, per-file bundles, compact-header renames) from one fold, and
  `Reflection::DefinitionSites.for_fold` reads the bundles ([`reflection.md`](reflection.md)). The provider MUST
  NOT fold a second time for the bundles, and MUST hand the reader the bytes of the buffer the fold read.
- Every `null` MUST be logged as one line on standard error naming its reason. The reasons are a closed list:
  `no_target`, `syntax_error`, `buffer_unsynced`, `implicit_local`, `opaque_receiver`, `unknown_self`,
  `chain_truncated`, `stray_copy`, `singleton_hook`, `external_unknown`, `unsettled_no_definer`, `no_definer`,
  `refined`, `site_unrecoverable`, `target_moved`, `rbs_site_unavailable`, `generated`.
- `textDocument/definition` is a position request (§ "Request order and cancellation") and runs in the request
  scope (§ "The request scope").
- A method answer starts from the receiver's static class: for an implicit-self call the owner of the enclosing
  `def`, else the class the receiver's type names. Where the value may be an instance of a project subclass,
  includer or extender of that class (`self`, implicit or written, and any receiver whose value is not of exactly
  its class), the answer also lists what such a class defines ahead of the static class, or refuses where the
  objects that may run the code are beyond the tables (§ "Overrides"). A wrong single location is worse than a list
  or a refusal, so the static class is never answered alone where an override may run (the coordinator's ruling
  of 2026-12-05 on [#3701](https://github.com/rigortype/rigor/pull/3701); it replaces the static-class rule this
  section stated for self calls).

### Positions

- A site is byte ranges into one file's bytes, with the SHA-256 of those bytes. It MUST be converted to UTF-16
  with a line index over those same bytes (§ "Positions").
- The bytes are the open buffer's when the target is open, else the file's on disk. The digest compared with the
  fold's MUST be computed from the bytes that were parsed, never taken from a digest the request scope memoised by
  path (`Cache::FileDigest.hexdigest`).
- A `def` site is read by the def handle's node id and MUST be dropped unless the node's name, source fingerprint
  and lexical nesting equal the handle's. There is no fallback by name.
- A file's `def` sites for a key are the handle's node and every other `def` of that owner, name and side the
  file's def rows hold. A handle keeps one `def` per file; the rows keep them all.
- A file's `def` sites are its whole site set for the key only when the handle names a `def` of that name and the
  key's slot is neither possible nor contested. Otherwise another definer of the key may stand in the file (an
  `attr_*`, a `define_method`, an alias), and the member reader MUST supply its site or the answer is
  `site_unrecoverable`.
- Every file that contributes a candidate MUST yield a site for it. If one does not, the whole answer is `null`
  (`site_unrecoverable`, or `target_moved` when the bytes moved under the request).
- The server MUST NOT persist a position, MUST NOT add one to a discovery table, a seed bundle or a cache key, and
  MUST NOT take one from the first-seen site table or from the project-wide def-node slot.
- An RBS site MUST come from parsing the `.rbs` file its declaration's buffer names, as that file is now. The
  server MUST NOT read a position from the loaded environment, and MUST NOT emit a synthetic buffer name, a
  `virtual:` buffer or a path that does not exist.

### Targets

| Under the cursor | Answer |
| --- | --- |
| A local, a parameter, a block parameter | Its declaration. No fold and no typing. The implicit `it` (by node type, never by name) and a numbered parameter: `implicit_local`. |
| A constant naming a project class or module; a `class` / `module` header | Every header and every constant write that declares it, in every declaring file. |
| A constant RBS alone declares | Every RBS declaration of the type name. |
| A value constant; a literal `const_set` on `self` | Every write. |
| A method call's name | The sites of its candidate set (below). |
| A `def`'s name | That `def`, always, and the other `def`s of its key (its owner, name and side, in every file) where the key's site set is whole. |
| `Foo.new` | A project `self.new` if one resolves; else `initialize`; else the class's own sites. |
| Anything else | `no_target`. |

The receiver's class and side come from its type, as hover maps them. A union answers the union of its members'
answers; a member that refuses refuses the request, a member with no definer of the name included. `Dynamic`,
`top`, `bot`, an intersection, or a union holding one: `opaque_receiver`. So is a receiver whose value may come from
where the typer reads only the static class (§ "The typed lane"). A block whose `self` is unknown, and a
`class << self` body: `unknown_self`.

An implicit-self call in a `def` of a module that extends itself, or that `module_function` covers, answers the
union of the instance-side and the singleton-side sets.

### Locals

A local, a parameter or a block parameter answers its declaration, read from the buffer's Prism tree by
`Reflection::LocalBinding`:

- A binding is a name in one local scope: the program, a `def`, a `class`, `module` or `class << x` body, a block
  or a lambda. A read or a write belongs to the scope Prism's `depth` names, so a write in a block to an outer local
  answers the outer declaration, a block parameter shadows an outer local, and a `def` or `class` body sees no outer
  local (a name there that the outer scope declares is a method call: `no_target`). A `def`'s receiver and a
  `class`'s superclass are read in the outer scope.
- The declaration is the declaring occurrence with the smallest offset: a parameter of any kind, a block-local
  `|;x|`, a write, an operator write (`x ||= 1` as the first write), or an assignment target (multiple assignment,
  `for x in`, `rescue => e`, a pattern capture, a regexp named capture when the literal regexp is on the left of
  `=~`). The order is source order by design; it differs from the parser's only where a heredoc is involved: the
  parser reads a heredoc body's interpolation before the code that follows the heredoc's opener on its line. A pin `^x` reads the binding it pins. A cursor on a declaration
  answers that declaration's binding.
- A named capture's declaration is its name inside the regexp. Where Prism gives the whole regexp as the target's
  location (a regexp with an escape), the name is found in the regexp's text as `(?<x>` or `(?'x'`; when that text
  does not hold it exactly once, the declaration is the whole regexp, and a cursor on the regexp addresses nothing.
- `...` as an argument answers the `...` parameter. An anonymous `*`, `**` or `&` parameter answers itself; an
  anonymous argument and `**nil` answer `no_target`.
- The implicit `it` (by node type) and a numbered parameter answer `implicit_local`. An `it` that reads a local
  named `it` answers that local.
- A name no local declares answers `no_target`: a symbol given to `local_variable_set`, a name only such a call or
  an `eval` string assigns, any position inside a string. A local whose scope calls `binding` or `eval` still
  answers its Prism declaration: those calls cannot add a local the parser reads.
- A position counts a cursor right after an identifier as on that name; not after an anonymous `*`, `**`, `&` or
  `...`.
- `Location.range`, and a `LocationLink`'s `targetSelectionRange`, is the declared name; `targetRange` is the whole
  declaring node (`x = 1`, `o: 1`); `originSelectionRange` is the name under the cursor.
- The buffer is the open buffer. A document not open, or one the server could not keep in sync, answers
  `buffer_unsynced`; a buffer that does not parse, `syntax_error`.

The log line is `definition: null (<reason>) for <uri>`.

### The candidates of a method

For a class, a side and a name, the candidates are:

1. **The hits**: the first entry of the resolution chain that records the name and, while that entry is possible,
   the next. Under an undischarged order mark, every entry that records it. An entry that also removes the name (a
   literal `undef`, `remove_method` or `undef_method`) is asked past, so the next definer joins.
2. **Block definitions**: every `def` of the name written in a concern block (`included do`, `prepended do`,
   `class_methods do`), in any project file, on the side it lands on: the singleton side for a `def` of
   `class_methods do` and for a `def self.x` of the other two, else the instance side. The block's `def` lands on
   every includer, and an `include` the mixin walk does not record leaves the includer's chain without the module
   ([#3606](https://github.com/rigortype/rigor/issues/3606)), so the candidates are not narrowed to the modules the
   class's chain holds until the walk records those spellings.
3. **Unnamed mixins**: when a mark on the chain says a module no name spells was mixed in, or a chain entry defines
   a mixin hook, every project module off the chain that records the name.
4. **Object extensions**: every project module that some method body passes to `extend`, or prepends to an
   object's singleton class, and that records the name.
5. **Unattributed definitions**: every `def` of the name, in any project file, that discovery files under no owner.
   A receiverless `def` written in another `def` of a class or module, with nothing but `def`s between it and the
   class body, defines an instance method of that class; it is a candidate only where that class is an
   instance-side entry of the receiver's chain.
6. **Under a taint**: every project entry of the chain that records the name, wherever it sits, and every project
   module off the chain whose instance side records the name.
7. **Externals**: each external entry that may answer ahead of the last hit, or anywhere among the mixins under an
   undischarged order mark.

| The set | Answer |
| --- | --- |
| The chain was cut, or a singleton copy is stray | `chain_truncated`, `stray_copy` |
| A singleton-side hook edge may sit ahead of the last hit | `singleton_hook` |
| A refinement in effect reaches the receiver's class, an entry of its chain, or cannot be read | `refined` |
| An external that may answer is one RBS does not know and the project does not declare | `external_unknown` |
| An external that may answer is a module the project declares, and some declaring body of it holds a direct statement other than a constant write, a nested declaration, `extend ActiveSupport::Concern`, or an `included` / `prepended` / `class_methods` block; or no body holds the `extend` | `external_unknown` |
| No hit, and an undischarged mark that says the set of mixins is unknown | `unsettled_no_definer` |
| No hit, and only order marks | The RBS declarations of the externals that declare the name; `no_definer` when none does |
| No hit, no external that may answer, no mark | `no_definer`, never the `method_missing` Ruby calls instead |
| Otherwise | The sites of candidates 1–6 and the RBS declaration of every external that declares the name |

A candidate that is a plugin-generated or synthetic method with no literal the reader can re-find: `generated`.

The declaring-body test in the fifth row reads each declaring file's direct body statements, parsed from its
bytes; the discovery tables cannot answer it. A statement of any other kind refuses.

*Known limits.* The answer can be a wrong single location wherever the program does something the discovery
tables do not record; the set of such shapes is open-ended. The witness holds `residual` fixtures as examples of
the classes found so far, described in [`inference-engine.md`](inference-engine.md) (the `candidate_set` entry,
"Residuals"): an object extended or a module mixed in where the tables file no mark, a removal or a definition on
a receiver that is not a constant, a lexical shadow by a member-less nested module, and the shapes a taint marks
without the tables being able to name the owner. Three of them the amendment names:
- a module that is not the project's is mixed in by a call the tables cannot name (`include(*MODS)`) and defines a
  name the chain also defines (`g1`; the answer refuses where that call's mark stands up to the first hit,
  § "The syntactic lane");
- a project module on the chain reopens a library module, and the library's body defines the name (`r3b`);
- a library adds a method to a core module with neither a signature nor its plugin (`mp`; with
  `rigor-activesupport-core-ext` configured, the core module's external entry declares the name and its
  declaration joins the answer).

### Lanes

- A local target MUST NOT run the discovery fold or type the file.
- A constant, a header, a `def` name and an implicit-self call written in a `def` and outside every block MUST NOT
  type the file. The call's owner and side are those discovery recorded for the enclosing `def`; a `def` it
  recorded no owner for goes to the typed lane.
- Every other target types the buffer once per request, through the position-index cache's one entry
  (`ProjectContext#with_scope_index`, § "The position-index cache"), called once. The lane reads the fold the
  index's scope was seeded from off the index (`PositionIndex#fold`) and MUST NOT fold for it: a request folds at
  most once for the index and once for the syntactic lane, and not at all for the typed lane when the cache serves
  the index.

### The syntactic lane

The lane reads the buffer's Prism tree for what is under the cursor, the request's fold view for everything else
(`ProjectContext#fold_view_for`: the seeded scope for owners, the fold's bundles for sites), and MUST NOT call
`ScopeIndexer.index`.

- **The buffer.** The lane answers only for a buffer the fold read: one of the configured files, whose bundle
  describes the buffer's bytes. For any other buffer a `def`'s name answers that `def` and every other target
  answers `no_target`.
- **A self call.** The call has no receiver, and no block, lambda, `class`, `module` or `class <<` body stands
  between it and its `def`; a call in the `def`'s parameter defaults counts. `self.name` is a call with a receiver.
  The owner and the sides are the ones the file's rows record for the `def`
  (`Reflection::DefinitionSites#def_key`): one side, or both for a `def` `module_function` covers. A `def` the rows
  file under no owner or no side (a top-level `def`, a `def` in a block or in another `def`, a `def` on another
  object's singleton) is the typed lane's: its `self` is read from the typed buffer. The answer is widened by
  overrides as § "Overrides" says, with `unknown_self` where the module's includers are beyond the tables.
- **Both sides.** An instance `def` of a module that extends itself (a bare `module_function` is recorded so) is
  asked on the singleton side as well. The answer is the union of the sides' answers: a side with no definer
  contributes nothing, a side that refuses for any other reason refuses the request, and `no_definer` stands when
  no side has a definer.
- **The implicit tail.** Where the candidate set reports the implicit tail or declines as absent, the project's
  definers on `Object`, `Kernel` and `BasicObject` join (`Reflection.implicit_tail_definers`; a top-level `def` is
  `Object`'s). Where RBS declares the name on the tail the answer is `rbs_site_unavailable`, and where the chain
  ends in a superclass no table names, `external_unknown`. An instance of a class that descends from `BasicObject`
  without `Object` has no such tail, and nothing joins; its class object is an `Object` and has one.
- **No hit.** A set with no hit and no definer on the implicit tail refuses, whatever unnamed mixin, object
  extension or ownerless `def` stands beside it: `unsettled_no_definer` under a mark that says the set of mixins is
  unknown, else `no_definer`. Where the class is one RBS knows, a set with no hit is `rbs_site_unavailable` when
  its declaration holds the name (a project reopening of a core class records only the reopening's methods), and
  where it is neither the project's nor RBS's, `external_unknown`.
- **A class macro ahead.** Where a project entry of the chain ahead of the first hit names the method in a call no
  table reads as a definer (a class macro with a literal name: `delegate :name`, `alias_attribute :name, :other`),
  the answer is `site_unrecoverable`: Ruby calls what the macro defines, whose site only the member reader can
  give.
- **A dynamic mark through the first hit.** Where a project entry of the chain up to the first hit, that entry
  included, carries the dynamic mark for its side (`Inference::DefinerCandidates.dynamic?`: a computed
  `define_method`, `alias_method` or `attr_reader(*names)`, a `class_eval` string, a `send`, a removal under no
  literal name), the answer is `site_unrecoverable`: that code may define the name there, ahead of the hit or after
  a `def` the tables hold (`def greet` then `%i[greet].each { define_method(it) { } }`), at a site no table holds.
  An entry behind the first hit does not refuse.
- **No `method_missing`.** A name with no definer is never answered with the `method_missing` Ruby calls instead: a
  subclass's, an includer's or a gem's may stand ahead of the class's own.
- **Ownerless `def`s.** A concern block's `def` joins on the side it lands on only. A `def` nested in a `def` of a
  class joins only where that class is an instance-side entry of the receiver's chain. Any other ownerless `def`
  of the name joins. A receiverless `def` written directly in `class << expr` for an object joins an instance-side answer as
  `def expr.name` does: one on a local always, one on a constant that is no class where the set is tainted (it
  always is: such a method is an object extension).
- **Ownerless rows.** A file holding an ownerless row of the name whose bytes moved refuses with `target_moved`. A
  row of the name that is no `def` (a literal `define_method` or `alias_method` where no owner places it) refuses
  with `site_unrecoverable`: it may define the name on any class, and its site is the member reader's.
- **Refinements.** The refinement test (`CheckRules::ReceiverPredicates#refined_method_in_effect?`) is asked for
  every entry of the receiver's chain, under each spelling an external entry may resolve to and on the entry's own
  side, and for `Object`, `Kernel` and `BasicObject`. The test reaches an ancestor only through RBS, so asking the
  receiver's class alone would miss a refinement of a project superclass or of an included module. A chain cut at
  its budget refuses as `refined`.
- **A constant.** The reference is resolved by `Reflection::ConstantBinding.resolve`, which answers
  the name `Reflection.resolve_constant_type` found the type under, held to that type
  ([`reflection.md`](reflection.md)). The scope it is asked under carries the two facts the typer's scope carries
  at the read, taken from the declaration walk over the buffer (`Reflection::DefinitionSites#lexical_place`):
  `Module.nesting` (one entry per `class` / `module` keyword whose body holds the read, so a header's own path and
  superclass are read outside the body the header opens) and `self` as the innermost class's instance (in a
  receiverless `def` outside `class << self`) or its class object. The lane MUST NOT derive the nesting from the
  tree itself. Below `class << expr` or `def expr.name` for any `expr` but `self`, and where the walk lost the
  chain, the answer is `unknown_self`.
- **What a constant answers.** A binding the project declares as a class or module answers its headers and the
  constant writes that create it. `no_definer` where no source knows the name. `rbs_site_unavailable` for a class
  or constant RBS alone declares. `site_unrecoverable` for a value constant, for a constant the project writes that
  no source types, and for a binding no one name stands behind.
- **When a binding stands.** Ruby reads a constant in the lexical scopes, innermost first, then in the ancestors
  of the innermost one, then at the top level. A reference written with a leading `::` names the top level and is
  not asked any of the following.
  - A binding found through an ancestor or at the top level sits behind every ancestor of the innermost scope.
    It is `site_unrecoverable` where that scope's constant chain is *open* and the project holds another constant
    under the reference's first segment (a class or module some file declares, or a constant the census records
    a write of, under any other name). The chain is open where it carries an order mark (a conditional `include`,
    a mixin no name spells, a hook that mixes in), is cut, ends in a superclass written as an expression or
    created by a constant write, or holds an entry that is a constant the project binds (`S = Base; class C < S`,
    `Mod = A; include Mod`); and where the class object's own chain carries an order mark or is cut, which is
    where an `extended` hook and a class macro of an extended module leave theirs.
  - An ancestor that is not the project's and has no signature (a gem's class or module) does not open the
    chain, and what it declares is not known: a constant it owns is not seen, and the answer is the project's
    (`class CLI < Thor`, where `Error` is `Thor::Error`). Treating every such chain as open would refuse nearly
    every constant read in a class of a Rails application; the limit is stated, not closed.
  - An ancestor RBS knows, ahead of the binding's own on the chain, that declares the name answers
    `rbs_site_unavailable`: Ruby reads `File::Stat` for `Stat` in a subclass of `File`.
  - A path whose tail the ladder found through an ancestor of its head is `site_unrecoverable`.
  - A top-level binding read in a class that descends from `BasicObject` without `Object` is `no_definer`:
    Ruby raises there.
  - A binding is `site_unrecoverable` where a lexical scope nearer than its own, or an ancestor ahead of it, has
    a body that calls `const_set` with the name as a literal (in any file), or is declared in a file that holds a
    literal `const_set` or `autoload` of the name; or where the buffer holds one on any receiver and the binding
    is not the innermost scope's own. The census records neither call as a write. A `const_set` on a receiver in
    a file that is neither the buffer nor one that declares the scope is not seen.
  - A read inside a `class << self` body is `site_unrecoverable` where some `class << self` body of the buffer
    declares, anywhere in it, a class, a module or a constant write of the reference's first segment: Ruby may
    read a singleton class's constant, which no name spells. A declaration in another file is not seen.
- **A header.** A cursor on the last segment of a `class` / `module` header's path, or on the name a constant
  write assigns, answers the sites of the class the file's rows declare there
  (`Reflection::DefinitionSites#declared_name`); a write that creates no class or module is a value constant's,
  `site_unrecoverable`. Any other segment of a header's path, and its superclass, is a constant reference.
- **Locations.** Each site is converted with a line index over the bytes the reader read it from: the buffer's,
  another open document's (answered under that document's own URI), else the file's. An open document whose bytes
  are not the ones the fold read is `target_moved`.

### The typed lane

The lane answers every call the syntactic lane does not: a call with a receiver (`x.greet`, `self.greet`,
`x&.greet`, `Foo.new`, an operator), an implicit-self call with a block, a lambda or a class body between it and
the nearest `def` or with no `def` around it, and an implicit-self call in a `def` discovery files under no owner.
It reads the scope the typer built at the call for the receiver's type or `self`, and the request's typed index
(§ "Lanes") for everything else: the index's seeded scope for owners and the fold it was seeded from for sites,
read as the syntactic lane reads them. A buffer the fold did not read answers `no_target`.

- **The receiver's class.** The receiver's type maps to a class and a side as `call.undefined-method` maps it
  (`CheckRules::ReceiverPredicates.concrete_class_name`): a class object to its class's singleton side, an
  instance, a literal, a tuple, a hash shape or a refinement to its class's instance side. A union answers each
  member (§ "Targets"); `x&.m` leaves `nil` out. A type that names no class (`Dynamic`, `top`, `bot`, an
  intersection, an interface, a struct carrier) or a union holding one is `opaque_receiver`.
- **Where the receiver's value comes from** (`DefinitionProvider::ReceiverSource`). The typer types a method
  call's value from the static class's `def`, a block parameter from the signature of the method that yields, and an
  instance variable from the writes it sees, so the receiver is `opaque_receiver` where one of its values comes
  from:
  - a method call, but `Foo.new` on a constant naming a class whose class object has no project definer of `new`
    (its own, a superclass's, a module it or one of them extends); `super` and `yield` count as calls;
  - a block or lambda parameter, a multiple-assignment, `for`, `rescue =>` or pattern target, an operator write;
  - a global or class variable, or a constant that holds no class;
  - an instance variable that any project method writes from a value that is no literal, that a literal
    `instance_variable_set` names, that a class whose instances may run the `def` (it, a subclass, an includer)
    writes itself or may write through `instance_variable_set` on `self`, that is read outside an instance `def`,
    or that a project file names as the receiver or argument of `extend`, `include`, `prepend`,
    `define_singleton_method`, `singleton_class`, `instance_eval`, `instance_exec`, a reflective call
    (`Source::ReflectiveCall`: a `send`, a `method(:m)` handle, `bind_call`) naming one of them or a name no literal
    spells, or `extend_object` (a text test, then a parse of each file that spells it);
  - a local its scope reads or writes reflectively, or widens: an occurrence of it is the receiver of one of those
    calls, `self` or an argument of such a reflective call, an argument of `extend_object`, the object of
    `class << x`, or the receiver of `def x.name`.

  It reads through the syntax that passes a value on: parentheses, `begin` with its `rescue` and `else` bodies, a
  rescue modifier, `if`, `unless` and the ternary, `&&` and `||`, and a local write's value, and from a local to
  every write of it in the scope that declares it.
- **`self`.** An implicit-self call and a `self.` receiver read `self`'s type at the call. It is the typer's
  model only where no block stands between the call and its `def` or class body but one the typer proves runs
  under its caller's `self` (`Inference::SelfPreservingBlock`: a catalogued iterator such as `each`, `map`,
  `times`; issue #316), and where every `def` around the call is in such a place too: a `def` written in an
  `included do` block lands on the includer, and the typer reads the module as `self`. Elsewhere the answer is
  `unknown_self`, and so it is at the top level, in a `def` at the top level and in a `def` of another object's
  singleton, where the typer has no `self`, and in a `class << self` body, whose `self` is the singleton class (a
  `Module` method answers there). A receiver read from `self` (an instance variable, an implicit-self
  call, `super`) is `unknown_self` where `self` is.
- **Both sides.** Where `self` is the owner discovery filed the enclosing `def` under, the sides are the `def`'s:
  both for a `def` `module_function` covers. An instance of a module that extends itself is asked on the singleton
  side as well, as in the syntactic lane.
- **A union.** The answer is every member's sites. A member that refuses refuses the request, a `no_definer`
  included: Ruby calls that member's `method_missing`, or a definer the tables do not hold. A union with no member
  left (`nil&.m`) is `no_definer`.
- **A method another receiver does not reach.** For a receiver other than `self`, where the name is private or
  protected on a project entry of the receiver's chain or on a project class or module that holds it, or where no
  entry of the chain records it and a top-level `def` does (a private method of `Object`), the answer is
  `no_definer`: Ruby calls `method_missing` there.
- **`Foo.new`.** A class object's `new` with a receiver answers the class's singleton `new` where the project
  defines one, else its `initialize`, else, where neither has a project definer (`no_definer` or
  `rbs_site_unavailable`), the class's own sites as a constant naming it answers them. Any other refusal for
  either stands.
- **A plugin's member.** Where a plugin answers the name on the member's type (the typer's synthetic-method and
  `dynamic_return` tiers, `MethodDispatcher.plugin_member_answers?`), the answer is `generated`: the tables hold no
  such member, so a project `def` of the name further up the chain is not what Ruby calls.
- **Overrides.** Every member's answer is widened as § "Overrides" says, `self` (implicit or written) included, with
  `unknown_self` for `self` and `opaque_receiver` for another receiver where the set is open. A receiver whose value
  is of exactly its class is not widened: a constant (the class object it names), a literal, and `Foo.new` on a
  constant as above.

### Overrides

A call whose receiver may be an instance of a project subclass, includer or extender of its static class (every
self call, and every typed receiver not of exactly its class) answers the static class's sites and the sites of
every definer such a class puts ahead of the static class on its chain
(`Reflection::DefinitionAnswer.with_descendants`, `Overrides.descendants`): a subclass's or includer's own `def`, a
module it mixes in ahead, an extender's singleton `def`. A refusal of the static class's own answer stands, its
`no_definer` included: a subclass's definer does not answer for a class that lacks the name. The answer refuses
with the reason of the first such entry that may define the name out of the tables' sight: an external entry
(`rbs_site_unavailable`, `external_unknown`), an entry a class macro names it on, or an entry ahead of the static
class that carries the dynamic mark (`site_unrecoverable`).

The set is *open* where the objects that may run a module's instance side are beyond the tables
(`Overrides.open_includers?`): every project module's instance side is, but a module that is its own extender
(`extend self`, `module_function`, whose module object runs it). The tables need not hold every includer: a Rails
helper the framework mixes into its views, a concern a test class includes, a module mixed into a gem's class or
into `Object`. An open set refuses: `unknown_self` for a self call, `opaque_receiver` for another receiver.

The tables do not read every Ruby file of the project, so the lanes read the others' trees too
(`DefinitionProvider::Corpus`, over each file's `CorpusFacts`, parsed for the configured `target_ruby` and kept
between requests by the file's digest and that version in the project context's `CorpusCache`). The project's Ruby files are every `.rb`, `.rake`, `.ru`, `.gemspec` and `.thor`
file under the configuration file's directory, `Rakefile`, `Gemfile`, and the files under `bin/` and `exe/` that start
with a Ruby shebang, less `vendor/bundle`, `.bundle`, `node_modules` and dot-directories.

- **A file the fold does not read** (a test, a rake task, a migration, a vendored library). The declarations there
  that subclass, include, prepend or extend the static class or a project class or module that holds it
  (`DefinitionAnswer.holder_names`), compared by the last segment of the name, join, and so do the declarations
  that subclass or mix in a joined one and the modules a joined one mixes in, to a fixpoint. Where a joined
  declaration's text spells the method's name (a setter as its attribute), defines under no literal name
  (`define_method`, `alias_method`, `method_missing`, a `class_eval`, a `send`, `delegate`), or mixes in a module no
  such file declares, or where such a file cannot be read, a widened answer is open.
- **A mixin the tables cannot place** (`Corpus#wild?`). Where any of the project's Ruby files mixes a module into an
  object no constant names (an `include`, `prepend` or `extend` on a local, a parameter or a call: `x.extend(M)`,
  `base.include(M)` in an `included` hook, `send(:extend, M)` or `method(:extend).call(M)` on one (any reflective
  call `Source::ReflectiveCall` reads as naming a mixin with a literal), `x.singleton_class.include(M)`, and an
  `extend_object` of one), or at the top level mixes in a module that is neither declared in one of those files nor
  known to RBS, every typed answer and every widened answer refuses: `unknown_self` for `self`, `opaque_receiver`
  for another receiver. Where a file mixes such a module into a project class or module (`L = Loud; extend(L)`, a
  `const_set` alias, `include(filter)`), the answers that refuse are those whose class's chain, or a class or module
  that holds it, names that target (`DefinitionAnswer.reached_names`), compared by the last segment. A call that
  passes only literals (`rdoc_files.include("README")`) is no mixin: `Module#include` raises on it. Nor is
  `extend_object` with other than one argument, nor a call on an unnamed object whose every argument is `Const.new`
  of a project class with no project definer of a singleton `new` and no undeclared superclass, which might make it
  a `Module` (`target_root.prepend(MenuItem.new(…))`). A file
  on disk that does not parse (an ERB template kept under a `.rb` name) is read as empty, since Ruby cannot load it;
  an open document that does not parse refuses everything, since its next edit is unknown.
- **A hook's mixin.** A mixin on the parameter of a class's or module's `self.included(base)`, `extended(base)`,
  `prepended(base)` or `inherited(sub)` hook (`base.extend(ClassMethods)`, `base.send(:include, M)`, an `include` in
  `base.class_eval { }` or `class << base`) lands on the owner's includers, extenders or subclasses: its holders,
  and the owner itself, which stands for a holder no table names (a test file's subclass).
  The files the fold does not read add theirs to the outside closure above, and a mixin no source declares, which
  may be the owner under another name, already refuses every answer its target reaches; so the set is known
  wherever no mixin's target is unknown (the case above refuses everything). An answer whose chain or holders name
  one of them refuses where the mixed-in
  module may define the name: one RBS knows that declares it, a project module whose instance chain records it,
  carries the dynamic mark or an opaque envelope for it, or holds an external entry that may, an outside module that
  may, and a module no source declares.

*Known limits* of the typed lane and the overrides, each a shape the tables and the corpus do not see: a subclass in
a gem (an installed gem, or one bundled under `vendor/bundle`), such as a Devise or InheritedResources controller
built on the host's `parent_controller`, which subclasses `ApplicationController` and overrides its methods; a file
that builds the method's name at run time; a `send` whose method name is no literal; and a `const_get` or `eval`
that names a module.

*Implementation:* `Rigor::LanguageServer::DefinitionProvider` (`SyntacticLane`, `TypedLane`, `ReceiverSource`,
`Corpus`, `CorpusFacts`, `Target`, `Files`), `Rigor::LanguageServer::CorpusCache`,
`Rigor::Reflection::DefinitionAnswer` (with `Absence` and `Overrides`), `Rigor::Reflection::DefinitionSites`, `Rigor::Reflection::LocalBinding`,
`Rigor::Reflection.method_definers`, `Rigor::Reflection::ConstantBinding.resolve`. *Pinned:*
`spec/integration/definition_witness_spec.rb` (owner level: each fixture in a child Ruby, the candidate owners
against Ruby's owner), `spec/integration/definition_position_witness_spec.rb` (position level, end to end: the
answer holds every location Ruby reports for the method, or is `null` with the pinned reason, or the fixture is a
reviewed residual), `spec/rigor/language_server/definition_provider_spec.rb`,
`spec/rigor/language_server/definition_provider/syntactic_lane_spec.rb` (one example per refusal reason, the lane
with `ScopeIndexer.index` raising, no first element taken of a candidate set),
`spec/rigor/language_server/definition_provider/target_spec.rb` (the lexical place, and its agreement with the
typed constant ladder over every constant read of the integration fixtures),
`spec/rigor/language_server/definition_provider/syntactic_lane_spec.rb` § "a self call a subclass or an includer
may override" (§ "Overrides"), `spec/rigor/language_server/definition_provider/typed_lane_spec.rb` (one example per
typed refusal, one
`with_scope_index` call per request inside the request scope, and the two lanes' agreement on every implicit-self
call in a `def` and outside every block of the integration fixtures), `spec/integration/definition_typed_witness_spec.rb`
(each typed fixture against the methods a child Ruby enters from the call; the review's shapes are
`spec/support/definition_typed_review_fixtures.rb`),
`spec/rigor/language_server/definition_provider/receiver_source_spec.rb` (the ivar text test),
`spec/rigor/language_server/definition_provider/corpus_spec.rb`, `corpus_facts_spec.rb` and
`spec/rigor/language_server/corpus_cache_spec.rb` (the corpus tests),
`tool/definition_oracle.rb` (falsifier
F-11: a project's tests under `TracePoint`, every call site asked, each answer read against the method Ruby
entered),
`spec/rigor/reflection/definition_answer_spec.rb`, `spec/rigor/reflection/definition_answer/constants_spec.rb`
(when a constant's binding stands, each row against Ruby), `spec/rigor/reflection/local_binding_spec.rb`.
`tool/definition_census.rb` reports the answer rate, the refusals and the taints over a project.

## References

`textDocument/references` (#3567, [ADR-136](../adr/136-references-and-rename.md) R3) answers the calls of the
method under the cursor that the server can stand behind, and says what it leaves out. A client cannot tell a
missing reference from one that does not exist, so the answer is partial and labelled: a wrong reference is worse
than a missing one, and a missing one is counted.

### The answer

- The server declares `referencesProvider`. The answer MUST be `Location[]` or `null`.
- A target is the name of a `def`, or the message of a call (a call, an attribute write, a compound write, a call
  target of a multiple assignment). Any other position answers `null` with `no_target`. The definer under the cursor
  is the `def`'s owner and sides as discovery files them (`Reflection::DefinitionSites#def_key`); a `def` of a file
  the analysis does not read answers `null` with `definer.outside-analysis`. For a call it is the definer each
  lookup from the receiver's own class sides lands on (`Reflection.method_definers`, closed and with one target). A
  call whose receiver or lookup the ledger cannot stand on answers `null` with that row's reason; one whose definers
  lie in two families answers `null` with `site.split-receiver`.
- The answer MUST hold exactly the rows of the name ledger (below) whose verdict is `bound`, each as the name
  token's range; a bound `super` row is a reference at its keyword. The family's `def` rows are in it only when the
  request's `context.includeDeclaration` is true. A `foreign`, `inert`, `other_name` or `unresolved` row MUST NOT
  be. Order is presentation: path, then offset.
- Every `null` MUST be logged as one line on standard error, `references: null (<reason>) for <uri>`.
- When the ledger holds an unresolved row, or a file the scan could not classify spells the name (an other text
  file, an unreadable or binary one), the server MUST send, before the response:
  - a `window/logMessage` (type 4) listing each unresolved row as `path:line:column shape reason` (1-based) and
    each such file, on every request;
  - a `window/showMessage` (type 3) counting them: how many references are shown, how many unresolved sites are
    not (how many of those have an untyped receiver, and how many files the typing deadline left untyped), and how
    many unclassified files mention the name. It is sent once per family and world token
    (`ProjectContext#world_token`): a repeated request for a family in the same world sends no second one, whatever
    other families were asked between and whatever its counts are (the typing deadline may cut it at another file;
    a file outside `paths:` the token does not cover may have moved); the log and the answer stay labelled. Rows in
    an unclassified file are counted with the file, not as sites.
- A `null` answer also sends a `window/showMessage` (type 3), `Rigor: no references here (<reason>).`
- `references` is a project request (§ "Request order and cancellation") and runs in the request scope
  (§ "The request scope"). Every request reads the world token, so a sibling saved since the last request is read
  as saved (#3634).

### The world it reads

- **The corpus** is every text file under the project root (the configuration file's directory) outside the vendor
  directories and git-ignored paths, each with one kind (`References::Corpus`): wider than `paths:`, so an
  executable without an extension and a `Rakefile` are read as Ruby.
- **The fold** is the request's fold view (`ProjectContext#fold_view_for`): the configured files, with the
  request's buffer in place of its file. A Ruby file of the corpus the fold did not read is typed against it.
- **Buffers.** The request's own document is read as its buffer. Any other open document is read from disk; one
  whose buffer is not its file's bytes is not an input of the request (ADR-124 WD2), and its open rows are
  `world.unsaved`.
- A location MUST be converted with a line index over the bytes its row came from.
- **The typing deadline.** A request types no file but the cursor's once 2 s have passed since it started
  (`ReferencesProvider::TYPING_DEADLINE`); the cursor's file is always typed, and the others in path order. The
  one-time costs of a cold or reset world are not counted, so its first request MUST NOT lose its budget to them
  (#3723):
  - the build of the request's context, measured: its fold view, where a cold world builds its RBS environment
    and walks every project file for discovery, and the mixin scan of every Ruby file, which a cold memo runs once;
  - the RBS definitions (with their ancestors) that typing builds for the first time, measured per thread by
    `Environment::DefinitionBuildClock` around `RbsLoader`'s cache-miss builders.

  A warm request builds its context in hundredths of a second and builds no definition, so its deadline stays
  real. A call row of a file left untyped is `world.incomplete`. Every other row of such a file is decided as usual.
  The answer then depends on the machine's speed, and the message says the deadline cut it short.

### The ledger's tier 2

Tiers 0 and 1 are the occurrence scan's (`References::OccurrenceScan`): a row for every identifier-boundary
match of the name, with the verdict syntax decides. Tier 2 (`References::Ledger`) decides every row tier 1 left
open, for the family of the definer under the cursor.

**The family** (WD2) is `F`, the sides that define the name in `H`, and `H` the ancestors and project
descendants of every side of `F` and the project ancestors of those descendants (a module a subclass includes
overrides the definer for it), to a fixpoint; the descendants of an ancestor that does not define the name are never
read. `Object`, `Kernel` and `BasicObject` join `H` where the project defines the name on one and `F` holds a
class's instance side: every class's chain ends in them. A side is a class or module with `:instance` or `:singleton`;
both sides of a module whose `def` `module_function` covers are in one family. Ancestors are the project entries
of `Scope::ResolutionChain`; descendants are reverse ancestry (`References::ReverseAncestry`), every project
chain inverted on both sides, so a module's includers and prependers reach it on the instance side and its
extenders' class objects on the singleton side.

**The open includer set.** A module's includer set is open when it carries the object-extended mark, or when an
`include`, `prepend` or `extend` whose receiver is neither a constant nor lexical `self` names it or has an
argument that could be any module (`References::MixinScan`, which reads every Ruby file of the corpus). A literal
that cannot be a module opens nothing, and a receiverless `include(...)` that is another call's argument (an
RSpec matcher) is no mixin call. A spelling that a constant write anywhere in the corpus binds, or whose namespace
one binds, may be any module, and opens every module's includer set (`ReverseAncestry#alias_bound?` over
`References::CorpusCensus`, which reads every Ruby file of the corpus, the ones outside `paths:` included: `L = Loud`,
`SomeGem::Helpers = Loud`, `NS = Loud` read as `NS::Inner`, a literal `const_set`; a `const_set` whose name is no
literal binds every spelling). So does an object extension the indexer marked under such a name, or for an argument
that names no constant (`M.dup`; `Inference::ObjectExtensions`, which the candidate set reads over the fold's census).
A constant path the project neither declares nor writes (`config.include FactoryBot::Syntax::Methods`,
`logger.extend(SomeGem::TaggedLogging)`) is a library's module and opens nothing. This is the one reader of that fact for references; the definition reader's
unnamed and object-extended modules agree with it on the definition fixtures `h5`, `h6`, `h7`, `h7b` and `ty2`.

| Row | Verdict |
| --- | --- |
| `def` | `bound` when its owner's side is in `F`; `foreign` when proven outside `H` (a class not in `H` whose ancestry the tables place, other than `Object`, `Kernel` and `BasicObject`, or a module whose includer set is closed and none of whose descendants is in `H`); else `definer.unowned`. A class whose chain is cut, or ends in a superclass written as an expression or created by a constant write, is not placed. A `def` discovery files under no owner is `definer.unowned`; one in a file the fold did not read is `definer.outside-analysis`. |
| A call | Typed below. |
| `super` | The name looked up past its `def`'s owner (`Scope::ResolutionChain#ancestors_start`): on the owner's chain for a class, on every includer's for a module, `site.open-mixin-self` for a module whose includer set is open. In a block inside the `def`: `site.unknown-self`. In a `def` discovery files under no owner: `definer.unowned`; in a file the fold did not read: `definer.outside-analysis`. |
| A signature word (a `.rbs` file's, an rbs-inline comment's) | `mention.unparsed`: R3 types no signature. |

**A call.** Its receiver's type gives the receiver sides; RT is each side with its project descendants. For an
instance of a module, RT is the module's descendants, and a module whose includer set is open answers
`site.open-mixin-self` for an implicit `self` and `surface.incomplete-hierarchy` otherwise. Each side's lookup
lands where `Reflection.method_definers` says, read only when `closed?` holds with one target: in `F`, outside it
(another project `def`, or an RBS declaration on a library class), nowhere, or not at all. The first that holds
decides:

| Holds | Verdict |
| --- | --- |
| `self` is unknown and the receiver reads it: an implicit or explicit `self` or a chain from one, at the top level or in a block whose `self` the engine does not model | `site.unknown-self` |
| The receiver's type has a `Dynamic` or `top` member | `site.untyped-receiver` |
| The receiver is a lower bound: rooted at an inferred parameter; or a value it may hold (`References::ValueSources`: the whole receiver expression, parentheses, `begin`, the rescue modifier, `if`, the ternary, `&&` and `||` included, a local followed to every write of it in its `def` or body) comes from `self` (`self` itself, a receiverless or `self.` call, a `send`, `public_send`, `__send__` or `method(...)` on `self` included, or an instance variable read) while `self`'s class or module has any project descendant, includer or extender, whatever it defines, or is a module whose includer set is open, or some project class is unplaced (`Class.new(K)`, `class X < expr`) (`ReceiverReads#self_open?`); or reads an instance variable that code anywhere in the corpus may write on another object (`instance_variable_set`, an `instance_eval` or `instance_exec` block; a computed name, or an `instance_eval` of a string, makes every one so); or holds a call on another receiver that some entry of a project descendant's chain ahead of its class may answer (a library module answers unless RBS knows it and it lacks the name; an extender's copy of the module's own def is not an override), or, on an untyped receiver, a call of a name the project defines anywhere; or holds a class or global variable or `yield` | `site.lower-bound-receiver` |
| A plugin's `dynamic_return` answered the call | `site.plugin-answered` |
| The receiver is rooted at a local a loop, block or lambda of the same `def` writes | `site.fragile-flow` |
| The type names no class (an intersection, a carrier with no arm), or an instance of `Object`, `BasicObject` or `Kernel` | `site.unresolved-class` |
| Lookups land inside and outside `F` | `site.split-receiver` |
| A lookup lands on a definer whose class the tables cannot place (above) and that is not in `F` | `surface.incomplete-hierarchy` |
| A lookup's set is not closed | `surface.open` for a removal, a rewritten surface or an unnamed mixin; `definer.unowned` for a block or unattributed `def`; else `surface.incomplete-hierarchy` |
| A lookup finds no definer | `site.forwarding-receiver` where a `method_missing` other than `BasicObject`'s may answer, else `site.unresolved-class` (for `super`: `site.forwarding-super`) |
| Every lookup lands in `F` | `bound`, unless the row is a compound write (`site.paired-accessor`: its other half is another name) |
| Every lookup lands outside `F` | `foreign` |

A `bound` or `foreign` verdict is `surface.incomplete-hierarchy` while a module outside `F` whose includer set is
open defines the name on its instance side (it may be mixed in ahead of any definer; for a module of a file the fold
did not read, one whose header's last segment some mixin call may name), or while the computation of `F` was cut; a `foreign` one is, too, while a module of `F` has an open includer set. `x&.name` does not look
`NilClass` up. A lookup's visibility is the first entry for the name along the receiver's chain that records one (a
`private :name` in a subclass with no def of its own is Ruby's ZSUPER entry, ahead of the definer's). A lookup whose
visibility is private, behind an explicit receiver other than `self`, or protected where `self` is not an instance of
that entry's class or a descendant, lands nowhere (`NoMethodError`, or a `method_missing`); one whose visibility the
tables hold as contested is not closed.

*Known limits.* References read no reflective spelling ([ADR-132](../adr/132-reflective-call-view.md) is R5b's): a
method a computed `define_method` overrides still reads as the family's, and a computed `send` is no row. A receiver
whose type a descendant's override of a method outside the receiver chain changes (a value passed in from such a
call into a parameter) is not read as a lower bound.

*Implementation:* `Rigor::LanguageServer::ReferencesProvider`, `Rigor::References::Ledger` (`Family`,
`ReverseAncestry`, `MixinScan`, `Lookups`, `VerdictRules`, `ReceiverReads`, `FileSites`, `ReceiverClasses`),
`Rigor::Inference::ObjectExtensions`. *Pinned:*
`spec/rigor/references/ledger_spec.rb` (one example per verdict and per `site.*` reason),
`spec/rigor/references/reverse_ancestry_spec.rb` (with the agreement of the two open-mixin readers),
`spec/rigor/references/mixin_scan_spec.rb`, `spec/rigor/references/must_not_break_corpus_spec.rb` (tier 2's rows
and reasons on the corpus), `spec/rigor/language_server/references_provider_spec.rb`.

## Rename

`textDocument/prepareRename` and `textDocument/rename` (#2730) rename a local variable, a parameter or a block
parameter of the open buffer. The decision and its reasons are
[ADR-136](../adr/136-references-and-rename.md): a rename is offered only when every spelling of the name is
classified and nothing can reach the name by a spelling the source does not fix; anything else is a refusal that
names its reason and its sites. There is no confirmation tier and no configuration key.

A method name (a call's message, a `def`'s name) answers the refusal `target.method`, "method rename is not
available yet". Every other position (a constant, an instance variable, a symbol, a keyword label at a call site,
whitespace) answers `null`.

### The answer

- The server declares `renameProvider: { prepareProvider: true }` to a client that declares
  `textDocument.rename.prepareSupport`, and `renameProvider: true` to any other.
- `prepareRename` MUST answer `{ range, placeholder }`, the name under the cursor and its range, or `null`, or a
  refusal. A cursor right after a name counts as on it.
- `rename` MUST recompute everything from the buffer. It MUST NOT trust what `prepareRename` answered.
- An edit MUST be a `WorkspaceEdit` with one `TextDocumentEdit` in `documentChanges`, carrying the buffer's
  version. It MUST edit name tokens only, with one exception: a shorthand pair `x:` (in a hash, in keyword
  arguments, in a hash pattern) keeps its key and gains the new name as its value (`x: total`), as an insertion
  after the key. Every range is UTF-16, converted against the buffer's bytes (§ "Positions"). Text in a string, a
  heredoc, a comment, a symbol or after `__END__` is never edited.
- A new name equal to the current name answers a `TextDocumentEdit` with no edits.
- A refusal MUST be the error `RequestFailed` (-32803). Its message is `Cannot rename: <first reason> (line
  <n>) [<code>]`, where the line is that of the reason's first site and is left out when it has none. Its `data`
  is the full list of reasons, each `{ code, sites }` with `sites` a list of ranges.
- Both requests are position requests (§ "Request order and cancellation"). Neither runs the discovery fold nor
  types the file.

### The local table

The reasons are a closed list. A rename is refused when any holds; `rename` reports every standing reason, and
otherwise the new-name reasons.

| Code | Refuses when | Sites |
| --- | --- | --- |
| `local.buffer-unsynced` | The document is not open, or the server could not keep it in sync | none |
| `client.cannot-apply` | The client does not declare `workspace.workspaceEdit.documentChanges` | none |
| `local.unparsed` | The buffer has a syntax error | none |
| `target.method` | The target is a method name (a call's message, a `def`'s name): method rename is not available yet | the name |
| `local.implicit` | The target is the implicit `it` or a numbered parameter | none |
| `local.anonymous-parameter` | The target is an anonymous `*`, `**` or `&` parameter, or `...` | the parameter |
| `local.reflective` | The local's scope, or a block or lambda inside it, can read or write a local by name (below) | each such spelling |
| `local.keyword-parameter` | The local is a required or optional keyword parameter of a `def`, a block or a lambda: callers pass its name | its declaration |
| `local.named-capture` | A regexp named capture assigns the local: the group's name is its name | each capture |
| `local.unclassified` | Prism's `depth` resolves a spelling to the local's scope that `Reflection::LocalBinding` did not list as an occurrence, or the reverse | each spelling |
| `local.new-name-invalid` | The new name is not a local's name: `<name> = nil` does not parse as one local-variable write of it (a keyword, a constant, a numbered parameter, `x?`, an empty or spaced word), or it is `it` | none |
| `local.new-name-taken` | The re-parse differs (below) and the local's scope, a scope enclosing it or a scope nested in it has a local of the new name | each such local's declaration |
| `local.would-shadow-call` | The re-parse differs and the local's scope, or a block inside it, calls the new name without a receiver | each call |
| `local.warning-change` | Nothing reads the local, and the new name adds or drops a leading underscore (below) | its declaration |
| `local.rebinds` | The re-parse differs and neither of the two reasons above applies | none |

**`local.reflective`.** The local is refused when `Reflection::LocalBinding#reflective?` holds for it; the sites are
`#reflective_sites`. The nine *reflective methods* are `binding`, `local_variables`, `local_variable_get`,
`local_variable_set`, `local_variable_defined?`, `eval`, `instance_eval`, `class_eval` and `module_eval`. Each
spelling has a reach:

- **The scope.** A call of one of the first six on any receiver, or of one of the last three with an argument (the
  block form reads no local by name and does not refuse), refuses the locals of the scope it stands in and of every
  scope around it up to the nearest `def`, `class` or `module` body. A call in a nested `def` does not refuse an
  outer local, and a call in the scope around a block does not refuse the block's own locals.
- **The def.** Every local of a `def` named after a reflective method is refused, blocks inside it included:
  `super` and `method(__method__).super_method` there are the inherited method running in that frame.
- **The program scope.** A local of the program scope is refused when the file names `TOPLEVEL_BINDING` or `ERB`,
  as a constant (bare, `::` or `Object::`) or as a literal symbol or string (`const_get(:ERB)`): `ERB#result`
  evaluates in `TOPLEVEL_BINDING` by default.
- **The file.** Every local of the file is refused when the file holds
  - a literal symbol or string whose value is one of the nine names, wherever it stands. It is a handle on the
    method (`method(:eval)`, `instance_method(:eval)`, `send(:eval, …)`, `&:binding`, `alias mine eval`,
    `define_method(:eval, &body)`, a hash key `binding:`), and a handle runs in whatever frame calls it;
  - the constant `TracePoint` or `DebugInspector`, a call of `set_trace_func`, `add_trace_func`,
    `binding_of_caller` or `of_caller`, or a literal symbol or string of one of those six names
    (`require "binding_of_caller"`, `const_get(:TracePoint)`): each hands a frame's binding to code outside the
    frame.
  - a call of `binding` on a receiver other than `self` (`blk.binding`, `make.binding`): `Proc#binding` is the
    binding of the frame the proc was made in, which may be any frame of the file. A bare `binding` and
    `self.binding` keep the scope reach.

Adjacent string literals (`"ev" "al"`) are joined before the value is compared; a string with an interpolated part
has no known value. A comment is not a mention.

**`local.warning-change`.** A local nothing reads (no occurrence with the role `read`; an operator write is not a
read) is refused a new name that adds or drops a leading underscore: `ruby -w` reports such a local as assigned but
unused only while its name has none, so either rename changes the warnings. A rename that keeps the underscore, or
keeps its absence, is not refused by this row.

**The re-parse.** Before an edit is offered, the edited buffer MUST parse without error to the original tree with
the new name at the local's occurrences and in its scope's `locals` and nothing else changed: every node class,
every non-location field and every `depth` equal (ADR-136 WD9 gate 4). A shorthand pair the edit expanded compares
as its value. A local of the new name in the same, an enclosing or a nested scope, and a method call of the new name, therefore
refuse exactly when the rename would change what some name resolves to. There is no separate visibility rule: a
collision is what the re-parse shows, and nothing else. Shadowing that changes nothing is offered, so that
renaming back is offered too (gate 5); so is a new name the scope calls only with arguments that stay a call
(`x = 1; puts x` to `puts` gives `puts = 1; puts puts`, which prints the same), while a bare `puts` in the scope
refuses.

**Limits.** These reach a local by a spelling the buffer does not hold, and are not refused: a callee that reads
the `Proc#binding` of a block it was given, in another file (in the same file the `binding` call refuses); a `binding` or `eval` reached through a name that is not a literal
(`send(name)`); `NameError#local_variables`, which lists the names of the frame that raised and is usually read
in another file; `TOPLEVEL_BINDING`, `ERB`, a `TracePoint`, another frame reader or a handle on a reflective method
set up in another file; and a
reader of parameter names (`Method#parameters`, `Proc#parameters`). A comment that names the local, an RBS-inline
annotation included, is not edited.

*Implementation:* `Rigor::LanguageServer::RenameProvider`, `Rigor::LanguageServer::LocalRename`,
`Rigor::Reflection::LocalBinding`, `Rigor::Reflection::LocalBinding::ReflectiveSpelling`. *Pinned:* `spec/integration/local_rename_witness_spec.rb` (each accepted
fixture runs before and after in a child Ruby and prints the same, re-parses to the same tree, and renames back;
each refused fixture's unchecked edit prints something else or does not run),
`spec/rigor/language_server/local_rename_spec.rb` (the table, and the closure of its node tables over Prism's
`depth` and `locals` nodes), `spec/rigor/language_server/rename_provider_spec.rb`.
