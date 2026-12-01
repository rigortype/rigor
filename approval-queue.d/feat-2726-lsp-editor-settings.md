# The editor-settings wire shape, its defaults and the client's push gate

- **PR:** [#3491](https://github.com/rigortype/rigor/pull/3491)
- **Issue:** [#2726](https://github.com/rigortype/rigor/issues/2726)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-01

## Background

#2726 settled the scope (presentation only, a `rigor` section, ignore-and-log, project-over-editor
precedence) but left the key spelling, the payload edge cases, the log channel and where the binding
document lives to the implementation.

## Options and trade-offs

- Key spelling: a flat `minimumSeverity` is shorter; a nested `diagnostics.minimumSeverity` matches the
  VS Code setting `rigor.diagnostics.minimumSeverity` one to one and leaves room for more diagnostic keys.
- `settings: null` in `didChangeConfiguration`: resetting to the defaults treats it as an empty section;
  keeping the current settings treats it as "no settings carried", which is what a client sends when it
  has nothing to say (vscode-languageclient sends it when no section is configured).
- Payload shape: requiring `{ rigor: {...} }` is strict; also accepting a bare section serves clients that
  send `init_options` directly, at the cost of logging foreign top-level keys as unknown.
- What "ignored" leaves in force (coordinator ruling in review round 1): the key's default resets a
  setting the user had working because of one typo; the current value keeps it. Chosen: a non-object
  `settings` payload or `rigor` section keeps the current settings whole (like `null`), an invalid value
  keeps that key's current value, and `{}` / `{ rigor: {} }` still reset to the defaults as an explicit
  empty section.
- Log channel: `window/logMessage` needs the writer in `Server`; the server's STDERR is the existing
  channel the wire log and editors already show.
- Spec home: `docs/internal-spec/` had no LSP page. Extending `config.md` would mix `.rigor.yml` with
  editor settings; a new `language-server.md` keeps them apart.
- Client: forwarding vscode-languageclient's own payload sends the whole `rigor` section read for the
  first folder; a middleware sending this folder's presentation keys fits one server per folder (#2720),
  and skipping a repeat of what `initialize` carried avoids invalidating the fresh project context.

## Decision

`diagnostics.minimumSeverity` (default `hint`) and `inlayHints`; `settings: null`, a non-object payload
and an invalid value keep what is in force; both the wrapped and the bare section are accepted; the log
is one STDERR line; the binding page is the new `docs/internal-spec/language-server.md`; the extension's
middleware sends the folder's presentation keys, and its gate skips repeats, holds pushes during a
restart and re-pushes each folder when the restart settles.

## To undo

Renaming a key changes `EditorSettings::Parser`, the extension's `editorSettings.ts` and `package.json`,
and both docs. Switching the log to `window/logMessage` changes the `log:` default in `Server.new`.
