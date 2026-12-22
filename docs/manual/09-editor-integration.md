# Rigor LSP — Editor Integration

`rigor lsp` is the in-process Language Server bundled with `rigortype`. It speaks the [Language Server Protocol](https://microsoft.github.io/language-server-protocol/) over stdio and provides live diagnostics, hover types, completions, navigation, inlay hints, rename, and code actions.

Design and packaging details live in [`docs/design/20260517-language-server.md`](../design/20260517-language-server.md) (v1), [`docs/design/20260517-lsp-hover-completion.md`](../design/20260517-lsp-hover-completion.md) (v2), and [`docs/adr/19-language-server-packaging.md`](../adr/19-language-server-packaging.md).

## Features at a glance

| LSP method | Behaviour |
|---|---|
| `textDocument/didOpen` / `didChange` / `didClose` | Incremental sync (`utf-16` positions); full-text `didChange` also supported. |
| `textDocument/publishDiagnostics` | Pushed on every `didChange` (200ms debounced), using canonical rule IDs (`plugin.<id>.<rule>` for plugins). |
| `textDocument/hover` | Markdown hover: receiver type + RBS signature for calls, FQN + singleton/defined-in path for constants, narrowed type for locals, canonical names for refinements. |
| `textDocument/completion` | Method completion after `.` and constant-path completion after `::`, with parse-recovery for mid-edit `obj.` / `Foo::` buffers. |
| `textDocument/definition` | [Go to definition](#go-to-definition) for locals, parameters, classes/modules, and typed method calls. |
| `textDocument/references` | [Find references](#find-references) for a method across all Ruby files in the project. |
| `textDocument/rename` / `prepareRename` | [Rename](#rename) for locals, parameters, and block parameters within the open file. |
| `textDocument/documentSymbol` | Outline tree (`class` / `module` / `def` with nesting). |
| `textDocument/inlayHint` | [Inline type and parameter-name hints](#inlay-hints). |
| `textDocument/codeAction` | [Quick fixes](#code-actions) to suppress diagnostics, open rule docs, or write an inferred signature to `sig/`. |
| `workspace/executeCommand` | Runs `rigor.server.openRuleDocumentation` for quick fixes. |
| `workspace/didChangeWatchedFiles` | Invalidates the per-session cache so saved files repropagate. |
| `workspace/didChangeConfiguration` | Updates [editor settings](#editor-settings), drops the cache, and re-publishes open files (`.rigor.yml` is re-read on save). |
| `window/showMessage` | Surfaces [configuration warnings](03-configuration.md) on `initialized` and when a save changes them. |
| `workspace/inlayHint/refresh` | Refreshes inlay hints when `lsp.inlay_hints` or editor settings change. |

Hover, inlay hints, completion, and signature help read the project from disk (including newly added files, edited `sig/`, or plugin-read files like `db/schema.rb`); the first request noticing a disk change rebuilds project state.

All LSP positions use UTF-16 code units, whereas `rigor check` prints byte columns. The VS Code extension's `rigor: check` task converts columns on completion; plain problem matchers (such as `$rigor` in `tasks.json`) will place findings after non-ASCII characters too far to the right.

## Prerequisites

The only prerequisite is **`rigor` on your `PATH`** (see [Installing Rigor](01-installation.md); `mise` shims are recommended so GUI editors find it). The [VS Code extension](../../editors/vscode/README.md) also checks `mise`/`asdf` shims and, as a last resort when no `rigortype` pin exists, offers to install a managed copy using Ruby 4.0.

Do **not** add `rigortype` to your project's `Gemfile`. `rigor lsp` runs from the same `rigor` binary as `rigor check`.

## CLI

```sh
rigor lsp [--transport=stdio] [--log=PATH] [--config=PATH]
```

- `--transport=stdio` — default and only v1 transport (TCP / Unix sockets are queued).
- `--log=PATH` — append wire messages and server debug output to `PATH` (default: stderr, no wire log).
- `--config=PATH` — mirrors `rigor check --config=PATH` (default: `Configuration.discover` from project root).

## Editor wiring

Every snippet below invokes `rigor lsp` directly. For legacy installs with `rigortype` in `Gemfile`, swap `rigor lsp` for `bundle exec rigor lsp`.

### Neovim — nvim-lspconfig

Add to `init.lua` (or `lua/plugins/`), then open a Ruby file in a Rigor-configured project:

```lua
local configs = require('lspconfig.configs')
local lspconfig = require('lspconfig')

if not configs.rigor then
  configs.rigor = {
    default_config = {
      cmd = { 'rigor', 'lsp' },
      filetypes = { 'ruby' },
      root_dir = lspconfig.util.root_pattern('.rigor.yml', '.rigor.dist.yml', 'Gemfile', '.git'),
      single_file_support = false,
    },
  }
end

lspconfig.rigor.setup({})
```

### VS Code — generic LSP client

Use the [VS Code extension](../../editors/vscode/README.md), a generic LSP-client wrapper, or a minimal `vscode-languageclient` extension:

```ts
const serverOptions: ServerOptions = {
  command: 'rigor',
  args: ['lsp'],
  transport: TransportKind.stdio,
};
client = new LanguageClient(
  'rigor',
  'Rigor Language Server',
  serverOptions,
  { documentSelector: [{ scheme: 'file', language: 'ruby' }] }
);
client.start();
```

### Helix

Add to `~/.config/helix/languages.toml` (list `solargraph` / `ruby-lsp` alongside `rigor` if used):

```toml
[language-server.rigor]
command = "rigor"
args = ["lsp"]

[[language]]
name = "ruby"
language-servers = ["rigor"]
```

### Emacs — Eglot

```elisp
(require 'eglot)
(add-to-list 'eglot-server-programs '(ruby-mode . ("rigor" "lsp")))
;; Or for ruby-ts-mode (Emacs 30+):
(add-to-list 'eglot-server-programs '(ruby-ts-mode . ("rigor" "lsp")))
```

### Emacs — lsp-mode

```elisp
(with-eval-after-load 'lsp-mode
  (lsp-register-client
   (make-lsp-client
    :new-connection (lsp-stdio-connection '("rigor" "lsp"))
    :activation-fn (lsp-activate-on "ruby")
    :server-id 'rigor)))
```

## Editor settings

Personal display preferences come from the editor (`initializationOptions` and `workspace/didChangeConfiguration` under `rigor`), not `.rigor.yml`. Only presentation is configurable — diagnostics remain identical across editors.

| Key | Values | Effect |
|---|---|---|
| `diagnostics.minimumSeverity` | `"error"`, `"warning"`, `"info"`, `"hint"` (default) | Minimum severity shown in this editor. |
| `inlayHints` | map of [kind](#inlay-hints) to `true` / `false` | Toggles each hint kind (on by default; cannot override a kind disabled in `.rigor.yml`). |

Invalid keys or types are ignored and logged to STDERR while keeping current values. Clients that send `workspace/didChangeConfiguration` must include the `rigor` section there as well as in `initializationOptions` (otherwise defaults are restored):

```lua
lspconfig.rigor.setup({
  init_options = { rigor = { diagnostics = { minimumSeverity = "warning" } } },
  settings = { rigor = { diagnostics = { minimumSeverity = "warning" } } },
})
```

VS Code sends `rigor.diagnostics.minimumSeverity` and `rigor.inlayHints.*` per workspace folder.

## Inlay hints

Four hint kinds are enabled by default, reusing per-file cached types across scroll/open requests:

| Kind | Example |
|---|---|
| `variableTypes` | `home = ENV["HOME"]` → `home: String?` |
| `blockParameterTypes` | `"ruby".then { \|name\| … }` → `name: String` |
| `returnTypes` | `def label = ENV.fetch("L")` → `def label -> String` |
| `parameterNames` | `"abc".center(10, "*")` → `width: 10, pad_string: "*"` |

Rigor omits hints where it cannot prove a type (`untyped`, unresolved calls), for obvious literals or `X.new` assignments, for methods already declared in RBS or inline `#:` / `# @rbs`, and for single or already-matching parameter names. Inside loops or blocks, value-level types (literals/ranges) are omitted. See [language-server specification](../internal-spec/language-server.md#inlay-hints).

Disable a kind project-wide in `.rigor.yml`:

```yaml
lsp:
  inlay_hints:
    parameter_names: false
```

In Neovim, enable hints with `vim.lsp.inlay_hint.enable(true)` and toggle kinds via `settings = { rigor = { inlayHints = { parameterNames = false } } }`. In VS Code, hints show automatically; configure `rigor.inlayHints.<kind>` or run `Rigor: Toggle Inlay Hints` for the session.

## Go to definition

- **Locals and parameters** (within the open file): jumps to the parameter, block parameter, or first assignment (`it` and `_1` are omitted).
- **Classes and modules**: lists all `class`, `module`, and constant-assignment declarations across the project using Ruby's constant lookup.
- **Method calls**: jumps to matching `def` declarations (including overrides in project subclasses and `initialize` / `new` on `Foo.new`). Inside a `def` without a receiver, resolves from the enclosing class; with a receiver, uses the inferred receiver type.

Rigor returns nothing rather than guess when it cannot stand behind every candidate — for example on `untyped` or call-returned receivers, metaprogrammed methods (`attr_reader`, `define_method`, `delegate`), RBS/stdlib-only targets, `method_missing` / refinements, unknown `self` in DSL blocks, modules without `extend self`, or unsaved target files. See [language-server specification](../internal-spec/language-server.md#definition).

## Find references

On a `def` or method call, lists all provable calls to that method (including `super`, overridden superclasses/mixins, and overriding subclasses) across every Ruby file under the project root.

Calls that cannot be typed reliably (unknown receivers, dynamic `self` blocks, `method_missing`, private/protected cross-object calls, unresolvable ancestry) and non-call mentions (symbols, strings, comments) are excluded. When any are omitted, a summary message reports the counts and incomplete/unsaved status; searches time-bound other-file typing at ~2s after cold start. See [language-server specification](../internal-spec/language-server.md#references).

## Rename

`textDocument/prepareRename` and `textDocument/rename` support local variables, parameters, and block parameters within the open file (preserving `{x:}` shorthand keys as `{x: new_name}`; strings, comments, and symbols are untouched). Method and constant rename are not yet supported.

Rename is refused with a reason when semantics could change — for example if `binding`, `eval`, `local_variables`, `TracePoint`, or `ERB` is in play, for keyword parameters, regexp captures, `it` / `_1`, name collisions, or changing a leading `_` on an unused variable. Requires editor support for `workspace.workspaceEdit.documentChanges`. See [language-server specification](../internal-spec/language-server.md#rename).

## Code actions

On a Rigor diagnostic, quick fixes offer:

- **Suppress `<rule>` on this line** (`# rigor:disable <rule>`, omitted where a comment cannot be placed such as heredocs, after `__END__`, or lines with an existing comment).
- **Suppress `<rule>` in this file** (`# rigor:disable-file <rule>` below shebang/magic comments).
- **Open the documentation for `<rule>`** in the [diagnostics catalogue](04-diagnostics.md).

On an undeclared `def`, the **Refactor…** menu (VS Code: Ctrl+Shift+R) offers **Write the inferred signature of `<Class>#<method>` to `sig/<path>.rbs`**, previewing what `rigor sig-gen --print` produces. It is omitted for private methods, `initialize`, `untyped` returns, unsaved/syntax-error files, unparseable `sig/`, or projects with an `effects:` block. See [language-server specification](../internal-spec/language-server.md#code-actions).

## Troubleshooting

**The server starts but no diagnostics appear.**
Confirm `.rigor.yml` or `.rigor.dist.yml` is discoverable from the project root, check `--log=/tmp/rigor-lsp.log` for plugin/RBS errors, and verify `rigor check <path>` works from the same root.

**A rule still fires although `.rigor.yml` turns it off.**
Check the startup `rigor:` warning notification (or `rigor check` STDERR) for misspelt keys or unknown `disable:` rule IDs.

**Completion popup is empty.**
Completions require a known receiver type (`rigor type-of <file>:<line>:<col>`). Mid-edit recovery handles `obj.` and `Foo::`, but other syntax errors return no completions.

**Hover shows `untyped` everywhere.**
Verify `signature_paths:` and `libraries:` in `.rigor.yml`, and check the LSP log for RBS load errors.

**Concurrent LSP sessions conflict.**
The LSP uses a read-only `Cache::Store` so multiple sessions do not race on `.rigor/cache`. File a bug with `--log` if you see corruption.

## Performance expectations

Targets on a warm 5K-file project: cold start < 3s (sub-1.5s with a warmed `.rigor/cache`), `publishDiagnostics` p95 < 500ms, `hover` / `inlayHint` p95 < 100ms (cached per file between edits), `documentSymbol` p95 < 50ms, and steady-state memory < 600 MB.
