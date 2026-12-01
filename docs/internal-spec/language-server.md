# `rigor lsp`: the language server

Status: **Draft, binding on the implementation.** This page holds the contracts of `rigor lsp` that a
client or a later change must keep. It starts with the editor settings (#2726); the rest of the server's
behaviour is described in [`docs/design/20260517-language-server.md`](../design/20260517-language-server.md)
and [ADR-19](../adr/19-language-server-packaging.md). The user-facing guide is
[manual ch. 9](../manual/09-editor-integration.md). A change to the behaviour below updates this page in the
same pull request.

The keywords MUST, MUST NOT, SHOULD and MAY are used as in [RFC 2119](https://www.rfc-editor.org/rfc/rfc2119).
"The server" is a `rigor lsp` process.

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
| `inlayHints` | object of kind name to Boolean | `{}` | Stored, not yet read. #2727 defines the kinds and their consumer. A kind name nothing reads yet is kept, without a log line. |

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
takes the project's switches as input. No `.rigor.yml` key feeds it yet, so the project side is empty; the
rule is pinned in `spec/rigor/language_server/editor_settings_spec.rb` for the key #2727 adds.
