# Rigor LSP — Editor Integration

`rigor lsp` is the in-process Language Server bundled with the
`rigortype` gem. It speaks the [Language Server Protocol](https://microsoft.github.io/language-server-protocol/)
over stdio and exposes Rigor's analyzer as a live editor experience —
diagnostics on every keystroke, hover-to-type, outline view, and
type-aware completion.

This page is the entry point for wiring it into your editor. The
design + capability matrix lives in
[`docs/design/20260517-language-server.md`](../design/20260517-language-server.md)
(v1) and
[`docs/design/20260517-lsp-hover-completion.md`](../design/20260517-lsp-hover-completion.md)
(v2). Packaging rationale is in
[`docs/adr/19-language-server-packaging.md`](../adr/19-language-server-packaging.md).

## Features at a glance

| LSP method | Behaviour |
|---|---|
| `textDocument/didOpen` / `didChange` / `didClose` | Incremental sync (`TextDocumentSyncKind::Incremental`): a `didChange` carries range edits, which are spliced into the buffer the server already holds instead of re-sending and re-parsing the whole document on every keystroke. Positions are read as UTF-16 code-unit offsets (`positionEncoding: "utf-16"`), so an emoji or other non-BMP character counts as two. The full-text change form stays supported. |
| `textDocument/publishDiagnostics` | Pushed on every `didChange`, 200ms debounced. Severity / rule / source map directly to Rigor's diagnostic taxonomy; the rule is the qualified id, `plugin.<id>.<rule>` for a plugin's diagnostic, as `rigor check` prints it. |
| `textDocument/hover` | Type-aware markdown. Per-node-class dispatch surfaces receiver type + RBS signature for method calls, FQN + singleton type + defined-in path for constants, narrowed type + bound-at for locals, canonical refinement names (`non-empty-string`, …) for `Refined` / `Difference` carriers. |
| `textDocument/completion` | Method completion after `.` (driven by inferred receiver type), constant-path completion after `::`. Composite receivers (Union → intersection of methods, Tuple / HashShape → ancestor nominal, Refined → underlying nominal) handled. Parse-recovery sentinel makes mid-edit `obj.` / `Foo::` buffers work. |
| `textDocument/definition` | [Go to definition](#go-to-definition) for a local variable, a parameter or a block parameter; for a class or module name; and for a method call, with or without a receiver, where Rigor knows the receiver's class. |
| `textDocument/references` | [Find references](#find-references) for a method, from its `def` or from a call: the calls Rigor can show reach that method, in every Ruby file of the project. Calls it cannot type are left out and counted in a message. |
| `textDocument/rename` / `prepareRename` | [Rename](#rename) for a local variable, a parameter or a block parameter, within the open file. A rename that could change what the program does is refused with the reason. Methods and constants are not renamed yet. |
| `textDocument/documentSymbol` | Outline tree from Prism AST: `class` / `module` / `def` with nesting. |
| `textDocument/inlayHint` | [Inferred types and parameter names](#inlay-hints) inline: a local's type where it is first assigned, a block parameter's type, an unsigned `def`'s return type, and the parameter name before a positional argument. |
| `textDocument/codeAction` | [Quick fixes](#code-actions) on a Rigor diagnostic: suppress it on its line or in the file, or open its rule's documentation. On a method nothing declares, a refactoring that writes its inferred signature to `sig/`. |
| `workspace/executeCommand` | Runs the one command the quick fixes use, `rigor.server.openRuleDocumentation`. |
| `workspace/didChangeWatchedFiles` | Invalidates the per-session `Environment` + `Cache::Store` cache so saved files repropagate. |
| `workspace/didChangeConfiguration` | Replaces the [editor settings](#editor-settings), drops the same per-session cache as `didChangeWatchedFiles`, then re-publishes the open files with the new settings. It does not re-read `.rigor.yml`; the next save does. |
| `window/showMessage` | One warning per [configuration warning](03-configuration.md) — the lines `rigor check` prints on STDERR, such as a key that has no effect or a `disable:` token that names no rule. Sent on `initialized`, and again after a save only when re-reading `.rigor.yml` changed the set of warnings. |
| `workspace/inlayHint/refresh` | Sent, to a client that supports it, when the [inlay-hint](#inlay-hints) kinds in force change: after a `workspace/didChangeConfiguration`, or after a save re-reads `lsp.inlay_hints` in `.rigor.yml`. The editor then asks for the hints it shows again. |

A hover, an inlay hint, a completion or a signature help reads the project
as it is on disk. A file added under a configured path, an edited `sig/`
file and a file a plugin read (`db/schema.rb`) reach the next request
without a watched-file notification from the editor. The request that
notices such a change rebuilds the project state, so it is slower once.

Every position the server sends — a diagnostic, a hover range, a symbol, a
selection range, an inlay hint, an edit — counts UTF-16 code units, and so
does every position it reads. `rigor check` prints columns as bytes, so
`x = "あ😀".foo` reports `foo` at column 15 there and at UTF-16 character
10 (0-based) from the server. The VS Code extension's `rigor: check` task
converts each column against the file as it is on disk when the run ends. A problem matcher
cannot convert, so a `tasks.json` entry run with the `$rigor` matcher, or
any other matcher that reads `rigor check` text, places a finding that
follows non-ASCII text on its line too far to the right.

## Prerequisites

The single prerequisite is **`rigor` on your `PATH`** — the same
executable `rigor check` and `rigor type-of` already use. Any of the
install channels in [Installing Rigor](01-installation.md) provide it;
`mise` is the recommended one because its shims make `rigor` available
to GUI-launched editors that do not inherit your shell environment.

The [VS Code extension](../../editors/vscode/README.md) also finds a
mise or asdf shim when `rigor` is not on `PATH`. When it finds no
`rigor` at all, it offers to install a **managed Rigor** into its own
storage with a Ruby 4.0 already on the machine, and uses it as its
last resort. For a release that carries its own lockfile (from v0.5.0
on; see [Installing Rigor](01-installation.md#from-the-releases-own-lockfile)),
it installs from that lockfile, frozen. A project that pins `rigortype` in `Gemfile.lock`,
`mise.toml` or `.tool-versions` is never served by it. See the
extension README's *Server discovery*.

Do **not** add `rigortype` to your project's `Gemfile`. Rigor is a
tool, not a library — installing it standalone keeps its Ruby version
and its dependencies out of your application's resolution. See
[Installing Rigor § Recommended — a runtime version manager](01-installation.md#recommended--a-runtime-version-manager).

The LSP server runs as `rigor lsp`, using the same binary as
`rigor check` / `rigor type-of`. There is no separate gem and no
addon registration.

## CLI

```sh
rigor lsp [--transport=stdio] [--log=PATH] [--config=PATH]
```

- `--transport=stdio` — default; only value accepted in v1. TCP /
  Unix-socket transports are queued.
- `--log=PATH` — append the wire log (each message in and out, one
  line each) and the server's debug output from the start of the loop to
  a file. Output before the loop starts still goes to stderr. Without
  it, no wire log is written and server-side logs go to stderr.
- `--config=PATH` — mirrors `rigor check --config=PATH`. Without
  it, `Configuration.discover` walks `.rigor.yml` / `.rigor.dist.yml`
  from the project root.

## Editor wiring

Every snippet below invokes `rigor lsp` directly, which works as soon
as `rigor` is on the editor's `PATH` (the `mise` shim path, an
`asdf` shim, or whatever your install channel set up — see
[Installing Rigor](01-installation.md)).

If you have an older, project-local install that puts `rigortype` in
the project's `Gemfile`, swap `rigor lsp` for `bundle exec rigor lsp`
(and add `cwd` / `BUNDLE_GEMFILE` as your editor requires). This is
a legacy fallback; new installs should not need it.

### Neovim — nvim-lspconfig

Add a custom server entry. `nvim-lspconfig` doesn't ship a built-in
preset for Rigor yet, so register it manually:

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

Place this in your `init.lua` (or under `lua/plugins/`). Restart
Neovim and open a Ruby file inside a Rigor-configured project; you
should see diagnostics appear on save and hover work via `K`. For a
legacy bundler-based install, set `cmd = { 'bundle', 'exec', 'rigor', 'lsp' }`.

### VS Code — generic LSP client

There's no first-party VS Code extension yet. Use a generic
LSP-client wrapper extension, or write a minimal extension that
registers the server:

```ts
// extension.ts (minimal example)
import { workspace, ExtensionContext } from 'vscode';
import { LanguageClient, ServerOptions, TransportKind } from 'vscode-languageclient/node';

let client: LanguageClient;

export function activate(context: ExtensionContext) {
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
}

export function deactivate() { return client?.stop(); }
```

For a legacy bundler-based install, set `command: 'bundle', args: ['exec', 'rigor', 'lsp']`.

Publish as a private extension or run via `--extensionDevelopmentPath`.
A community-maintained marketplace extension may surface later;
contributions welcome.

### Helix

Add to `~/.config/helix/languages.toml`:

```toml
[language-server.rigor]
command = "rigor"
args = ["lsp"]

[[language]]
name = "ruby"
language-servers = ["rigor"]
```

Helix auto-detects `.rigor.yml` via its project-root walk. If you
also use Solargraph / ruby-lsp, list them alongside `rigor` —
Helix runs multiple servers per language. For a legacy bundler-based
install, use `command = "bundle"` and `args = ["exec", "rigor", "lsp"]`.

### Emacs — Eglot

```elisp
(require 'eglot)
(add-to-list 'eglot-server-programs
             '(ruby-mode . ("rigor" "lsp")))
;; Or for ruby-ts-mode (Emacs 30+):
(add-to-list 'eglot-server-programs
             '(ruby-ts-mode . ("rigor" "lsp")))
```

`M-x eglot` in a Ruby buffer to attach. For a legacy bundler-based
install, replace `("rigor" "lsp")` with `("bundle" "exec" "rigor" "lsp")`.

### Emacs — lsp-mode

```elisp
(with-eval-after-load 'lsp-mode
  (lsp-register-client
   (make-lsp-client
    :new-connection (lsp-stdio-connection '("rigor" "lsp"))
    :activation-fn (lsp-activate-on "ruby")
    :server-id 'rigor)))
```

For a legacy bundler-based install, swap the connection list to
`'("bundle" "exec" "rigor" "lsp")`.

## Editor settings

Personal display preferences go to the server from the editor, not
from `.rigor.yml`, which the whole team shares. The server reads them
from a `rigor` section in `initialize`'s `initializationOptions` and
in every `workspace/didChangeConfiguration`, which applies them to the
open files without a restart.

Only presentation is configurable here, never what Rigor analyses: the
same file gets the same diagnostics in every editor, and `rigor check`
stays the truth.

| Key | Values | Effect |
|---|---|---|
| `diagnostics.minimumSeverity` | `"error"`, `"warning"`, `"info"`, `"hint"` (default) | The least severe diagnostic the editor is sent. The rest are hidden in that editor only. |
| `inlayHints` | an object of [kind](#inlay-hints) to `true` / `false` | Switches each inlay-hint kind; a kind left out is on. When the project's configuration switches a kind off, the editor cannot switch it back on. |

A key not in this table, or a value of the wrong type, is ignored and
named in one line of the server's output (its STDERR, which the
editor's LSP log shows), and the value already in force stays; the
other keys still apply. There is no
hover verbosity setting yet: the hover has one form.

The section may be sent as `{ "rigor": { ... } }` or on its own. A
client that sends `workspace/didChangeConfiguration` must carry the
section there too, not only in `initializationOptions`: a push without
it resets the settings to their defaults (Eglot, for one, sends `{}`
when it connects). With nvim-lspconfig:

```lua
lspconfig.rigor.setup({
  init_options = { rigor = { diagnostics = { minimumSeverity = "warning" } } },
  settings = { rigor = { diagnostics = { minimumSeverity = "warning" } } },
})
```

The VS Code extension sends its `rigor.diagnostics.minimumSeverity` and
`rigor.inlayHints.*` settings, each folder its own values.

## Inlay hints

The server answers `textDocument/inlayHint` with four kinds of hint,
each on by default. The server keeps each open file's types between
requests, so the requests an editor sends on its own (on open, after
edits, on scroll) type a file again only after it or the project
changed, and a request the editor cancels, or edits the file behind, is
answered without being run.

| Kind | Example |
|---|---|
| `variableTypes` | `home = ENV["HOME"]` → `home: String?` |
| `blockParameterTypes` | `"ruby".then { \|name\| … }` → `name: String` |
| `returnTypes` | `def label = ENV.fetch("L")` → `def label -> String` |
| `parameterNames` | `"abc".center(10, "*")` → `width: 10, pad_string: "*"` |

A hint states what Rigor proves, so Rigor shows none where it does not
know: no type hint for an `untyped` value or one with an `untyped`
part, none for a local assigned a literal or `X.new`, directly, as a
copy (`+''`, `[].dup`) or through a chained assignment (`a = @a = []`),
none for a `def`
that RBS or an inline `#:` / `# @rbs` annotation already declares, and
no parameter name for a single argument, an argument already named like
the parameter, an index call (`h[k] = v`), or a call Rigor cannot
resolve. Inside a loop or block, a type that names values (`1 | 2`, a
literal, an integer range) is not shown, since Rigor may know only the
first iterations' values there; a class type such as `String` is. The
same holds after a `for` loop in the rest of its method, and inside a
`loop do … end` block no type hint is shown at all. A type hint shows the
type hover shows; a return-type hint shows what `rigor sig-gen` would
write. The exact rules are in the
[language-server specification](../internal-spec/language-server.md#inlay-hints).

A project can switch kinds off for everyone in `.rigor.yml`; an editor
setting cannot switch them back on:

```yaml
lsp:
  inlay_hints:
    parameter_names: false
```

In Neovim, show them with `vim.lsp.inlay_hint.enable(true)`, and switch
a kind off with
`settings = { rigor = { inlayHints = { parameterNames = false } } }`.
In VS Code they show without setup: set `rigor.inlayHints.<kind>` to
`false` to switch a kind off, or run `Rigor: Toggle Inlay Hints`, which
turns every kind off (or on) for the session without touching
`editor.inlayHints.enabled`, which would hide every extension's.

## Go to definition

On a local variable, a parameter or a block parameter, go to definition
jumps to where it is declared: the parameter, the block parameter, or
the first assignment Ruby's parser reads as creating it (a plain or
operator assignment, multiple assignment, `for x in`, `rescue => e`, a
pattern capture, or a named capture of a literal regexp on the left of
`=~`). A write inside a block to a local of the enclosing scope jumps
to the enclosing declaration, and a block parameter that shadows a
local jumps to the block parameter. `...` passed on as an argument
jumps to the `...` parameter.

For a local, nothing is answered on the implicit block parameter `it`
or a numbered parameter (`_1`). A local is read from the open file
only, so it answers at once on any project size.

On the name of a class or module, whether a reference, a `class` or
`module` header, or `Name = Class.new`, go to definition lists every
place the project declares it: each `class Name` and `module Name` in
every file, the one with a superclass first, and each constant
assignment that creates it. The name is resolved as Ruby resolves it
where it is written, so `Foo` inside `module Admin` jumps to
`Admin::Foo` when there is one and `::Foo` to the top-level class.

On a method called without a receiver inside a `def`, it jumps to the
`def` that call reaches from the class the `def` belongs to: the
class's own, a mixin's or a superclass's, or a top-level `def`. When the
project gives Rigor more than one candidate, every one is listed and
the editor shows the list: a method the class defines in two files, a
`def` after a `remove_method`, a module mixed in under a condition, or
a `def` written inside a block that Rigor cannot attach to a class.
Where the class does something Rigor cannot follow (it defines or
removes methods under computed names, an object of it is extended at
run time, a module is mixed in by a call that names none), the list
also holds every other `def` of that name on the class's ancestors and
in the project's modules, since any of them may be the one that runs. On
the name of a `def` it lists that `def` and the other `def`s of the
same method.

On a method called with a receiver (`user.name`, `self.name`,
`user&.name`), and on a method called without one inside a block or a
class body, it reads the receiver's class from the type Rigor infers
for it, and answers as above for that class. When the receiver may be
one of several classes (`user || guest`), every class's method is
listed, and `x&.name` leaves `nil` out; if one of the classes lacks the
method, nothing is answered. Since `user` may hold an instance of a
subclass, the list also holds the method of each project subclass that
overrides it. On `Foo.new` it jumps to the project's `Foo.new` if there
is one, else to `initialize`, else to the class itself.

Rigor gives no answer where it cannot stand behind every candidate. A
single wrong jump would look the same as a right one, so these cases
answer nothing:

- a method that is not written with `def`: `attr_reader`,
  `define_method`, an alias, a `Struct` member (`site_unrecoverable`);
- a method or a class that only RBS or Ruby itself declares, such as
  `puts` or `String` (`rbs_site_unavailable`);
- a constant that holds a value rather than a class (`site_unrecoverable`);
- a class with an ancestor Rigor has no signature for, which may define
  the method first (`external_unknown`);
- a call that a refinement activated with `using` may answer (`refined`);
- a method nothing in the project defines, even where the class has a
  `method_missing`, and a private or protected method called on
  another object (`no_definer`);
- a class that defines or removes methods under computed names, up to
  the class that defines the method (`site_unrecoverable`);
- a target file that has unsaved changes in the editor (`target_moved`);
- a receiver whose class Rigor does not infer, such as an untyped
  parameter (`opaque_receiver`); on code without signatures this is
  most calls with a receiver;
- a receiver that holds the result of a method call (`make.label`,
  `item = make; item.label`), a block parameter, a global variable, or
  an instance variable the project sets from a call: the typed result
  is the method's in the class Rigor reads, and a subclass's override
  may return something else (`opaque_receiver`). `Foo.new` is read as a
  `Foo`, unless the project defines `new` for it;
- a local or an instance variable the project extends with a module
  (directly or through `send`), opens `class << x` on, or defines a
  singleton method on, whose class no longer says which method runs
  (`opaque_receiver`);
- a call inside a block that Rigor cannot prove runs with the
  surrounding `self`, such as a DSL block, a call in a
  `class << self` body, and a call at the top level (`unknown_self`); a
  block of a core iterator like `each`, `map` or `times` keeps `self`
  and is answered;
- a method a plugin supplies, such as a model's column reader or an
  association (`generated`), and one a class macro such as `delegate`
  or `alias_attribute` defines ahead of a `def` (`site_unrecoverable`);
- a file with a syntax error, and a file whose server copy has fallen
  out of step with the editor's.

Each case is logged with its reason in the server's output
(`definition: null (no_definer) for …`). A call without a receiver,
or on `self`, lists the method of the class the `def` is written in
and every override a project subclass or including class defines. It
answers nothing inside a module's instance methods (unless the module
uses `extend self` or `module_function`), such as a Rails helper or a
concern, since a class Rigor does not see may include it; and nothing
where another Ruby file under the project's directory that Rigor does
not analyze, such as a test or a rake task, declares a subclass of one
of those classes (directly or through another such file), or a module
one includes, that may define the method. Where any Ruby file of the
project mixes a module into an object whose class no name spells
(`x.extend(M)`, `send(:extend, M)` on a local), a call with a receiver
and a call on `self`
answer nothing anywhere in the project, since that module may stand in
front of any class's method; where a class mixes in a module Rigor
cannot name (`L = Loud; extend(L)`, `include(filter)`), they answer
nothing on that class, its ancestors and the classes that hold it. A
module's `self.included(base)` hook that mixes a module into `base`
counts as that module on each class that includes the hook's owner. For
a class or a method the
server reads the project's files as they are on disk, and the open file
as it is in the editor. The exact rules are in the
[language-server specification](../internal-spec/language-server.md#definition).

## Find references

On the name of a `def`, or on a method name in a call, find references
lists the calls of that method across the project: every Ruby file
under the project root, test files, `Rakefile`s and executables
included, not only the configured `paths:`. A method is taken together
with the `def`s it overrides and that override it: those of the same
name in its superclasses and the modules they include, and in its
subclasses. A `super` that reaches the method is listed at its keyword. Ask for declarations too and the
`def`s themselves are listed.

The list is partial on purpose. A call is listed only when Rigor can
show which `def` it reaches. These are left out:

- a call on a value of unknown type (`x.name` where nothing types `x`),
  or a call without a receiver inside a block whose `self` Rigor cannot
  tell (an RSpec `it` block, a DSL block);
- a call on a class with a `method_missing` that may answer it, or that
  reaches the method on some subclasses and another `def` on others;
- a call on a value that comes from `self` (`make.label`,
  `x = make; x.label`, `send(:make).label`, `@item.label`) in a class
  that has a subclass, an includer or an extender defining any method
  or assigning any instance variable, since that subclass may hand back
  something else; and `@item.label` where code anywhere in the project
  sets `@item` from outside (`instance_variable_set`, `instance_eval`);
- a call from outside the class to a private or protected method, which
  Ruby refuses (or hands to `method_missing`), a subclass's
  `private :name` included;
- a call on a class whose ancestry Rigor cannot pin down: a module mixed
  in by a call it cannot follow (`[A, B].each { |k| k.include(M) }`,
  `obj.extend(M)`, or a module named through a constant alias such as
  `L = M`, written in any file of the project), a superclass written as an expression (`class Sub < base`),
  a `remove_method`, a `class_eval` that writes the method;
- a symbol, a string or a comment that names the method, and a word in
  a template or another text file.

When anything is left out, the editor shows one message saying how many
calls are listed, how many were left out (and how many of those are on
a value of unknown type), and how many other files mention the name. It
shows it once for a method until the project changes.
The server's output log lists each one with its reason, as
`lib/use.rb:2:17 call site.untyped-receiver`. A file you have edited
but not saved, other than the one you asked from, is read as it is on
disk, so its calls are left out with the reason `world.unsaved`. A
request stops typing other files about two seconds after it starts, not
counting the one-time work of a cold start: loading the project's
signatures, walking its files, and building the definitions typing reads
for the first time (the file you asked from is always typed); a name spelled in very many files (`to_s`, `call`) leaves the
calls in the files it did not reach out, with the reason
`world.incomplete`, and the message says so. Where Rigor gives no
answer at all, the message names the reason instead. The exact rules
are in the
[language-server specification](../internal-spec/language-server.md#references).

## Rename

On a local variable, a parameter or a block parameter, rename changes
every place the open file spells it: its declaration, its reads and
writes, and its uses inside blocks that capture it. A shorthand pair
keeps its key, so renaming `x` to `total` turns `{x:}` into
`{x: total}`. Strings, comments and symbols are left alone.

Rigor renames only when it can show the program means the same
afterwards. Otherwise the editor shows why, for example:

- the scope calls `binding`, `eval`, `local_variables` or a relative
  (`instance_eval` and `class_eval` only when given a string), or the
  method itself is named after one, any of which can reach a local
  by its name;
- the file names one of those methods as a symbol or string
  (`method(:eval)`, `send(:binding)`), or uses `TracePoint`,
  `set_trace_func` or `binding_of_caller`: each can read any frame's
  locals, so every local in the file is then refused;
- the file uses `ERB` or `TOPLEVEL_BINDING` (top-level locals are
  refused);
- nothing reads the variable and the new name adds or drops a leading
  underscore, which would change Ruby's unused-variable warning;
- the name is a keyword parameter (callers pass it) or is assigned by
  a regexp named capture;
- the new name is not a valid local name, is already a local in the
  same scope, or would capture a method call or another local;
- the target is the implicit `it`, a numbered parameter (`_1`) or an
  anonymous parameter;
- the file has a syntax error.

On a method name the answer is that method rename is not available
yet. Rename needs an editor that applies versioned document edits
(`workspace.workspaceEdit.documentChanges`). Not seen by rename, and
so not protected: code in another file that reads a block's `binding`, code that
lists a frame's names through `NameError#local_variables`, and code
that reads parameter names through `Method#parameters`. A comment that
names the variable, a type annotation comment included, is not
updated. The exact rules are in the
[language-server specification](../internal-spec/language-server.md#rename).

## Code actions

On a Rigor diagnostic, the editor's quick-fix menu offers:

- **Suppress `<rule>` on this line** — appends `  # rigor:disable <rule>`
  to the line, or adds the rule to the line's existing `# rigor:disable`
  comment.
- **Suppress `<rule>` in this file** — adds `# rigor:disable-file <rule>`
  below the shebang and magic comments, or adds the rule to the file's
  existing `# rigor:disable-file` comment.
- **Open the documentation for `<rule>`** — opens the rule's entry in
  the [diagnostics catalogue](04-diagnostics.md) in the browser.

The line fix is not offered where a comment cannot go: inside a heredoc
or a string that spans lines, after `__END__`, or on a line that already
ends in another comment (`foo # note`), since a marker counts only as
the first thing in its comment. The file fix still is. Neither is
offered while Rigor is still checking an edit, or for a diagnostic no
comment can silence (one reported at `.rigor.yml`). The exact rules are
in the [language-server specification](../internal-spec/language-server.md#code-actions).

### Writing a method's signature

On a `def` that no RBS file and no inline annotation declares, the
editor's Refactor menu (VS Code: **Refactor…**, Ctrl+Shift+R) offers **Write the inferred signature of
`<Class>#<method>` to `sig/<path>.rbs`**. The line it writes is the one
`rigor sig-gen --print <file>` prints for that method, and it goes into
the file `rigor sig-gen --write` would write it to: a new file, or the
method's class in an existing one. The editor shows the change as a
preview first; nothing is written until you accept it.

The action appears only in the Refactor menu, not in the quick-fix
menu (Ctrl+.) or on the lightbulb the editor shows on its own: each
request types the whole file, which can take seconds on a large one,
and Rigor answers nothing else meanwhile. It is not offered for a method `rigor sig-gen` would not
write (a private one, `initialize`, one whose return types as
`untyped`), while the file has unsaved changes or a syntax error, when
the existing `sig/` file does not parse, or in a project whose
`.rigor.yml` writes an `effects:` block.

## Troubleshooting

**The server starts but no diagnostics appear.**

- Confirm your project has a `.rigor.yml` or `.rigor.dist.yml` (or
  the LSP root walk finds one). The LSP uses
  `Configuration.discover` — same logic as `rigor check`.
- Check the LSP log (`--log=/tmp/rigor-lsp.log`) for plugin-load
  errors or RBS-env build failures.
- Run `rigor check <path>` from the same project root; if it works
  there, the LSP should too. If `rigor check` fails, fix that
  first.

**A rule still fires although `.rigor.yml` turns it off.**

- Look for a `rigor:` warning the server showed when it started (or
  after the save that changed `.rigor.yml`): a misspelt key such as
  `undefined-method: "off"` at the top level, or a `disable:` token
  that names no rule, has no effect, and the server says so once.
  The same warnings appear on STDERR from `rigor check`.

**Completion popup is empty.**

- Completion only fires on a node with a known type. Receivers
  whose type collapses to `Dynamic[top]` produce no completions.
  Look at `rigor type-of <file>:<line>:<col>` to see what type the
  analyzer assigns the receiver.
- Mid-edit buffer support is best-effort. If parse fails AND the
  cursor isn't right after `.` / `::`, the v1 LSP returns no
  completions; deeper recovery is queued (see the open
  [`area:editor` issues](https://github.com/rigortype/rigor/issues?q=is%3Aissue+is%3Aopen+label%3Aarea%3Aeditor)).

**Hover shows `untyped` everywhere.**

- The analyzer hasn't loaded your project's RBS. Verify `.rigor.yml`
  has the right `signature_paths:` and `libraries:`. Check the
  LSP log for `RBS::DuplicatedDeclarationError` or similar.

**Concurrent LSP sessions conflict.**

- They shouldn't — the LSP uses a read-only `Cache::Store` so
  multiple processes against the same project don't race on the
  on-disk cache. If you see corruption, file a bug with the log.

## Performance expectations

Per LSP v1's design targets (warm session, 5K-file project,
current laptop):

- Cold start (`initialize` → first publish): < 3s.
- `didChange` → `publishDiagnostics`: p50 < 250ms, p95 < 500ms.
- `hover`: p95 < 100ms.
- `documentSymbol`: p95 < 50ms.
- `inlayHint`: the same class as `hover`. On a file that has not changed
  since the last request both are answered from the types the server
  keeps: measured warm on a 2,351-line file, a 60-line range at 6–16ms
  (p50) and a hover at about 1ms. The first request after an edit types
  the file once, 0.25–0.35s there for either, and about 0.05s on a
  513-line file.
- Memory steady-state: < 600 MB.

Cold start is dominated by RBS environment build; warm starts
(`rigor check`-warmed `.rigor/cache`) land sub-1.5s.

## Status + roadmap

As of v0.5.0, `rigor lsp` provides:

- diagnostics, hover, completion (methods, constant paths and hash
  keys), signature help, document symbols, folding ranges and
  selection ranges;
- [inlay hints](#inlay-hints) for local, block-parameter and return
  types and for parameter names, each kind switched on or off by an
  [editor setting](#editor-settings) or by `lsp.inlay_hints` in
  `.rigor.yml`;
- [go to definition](#go-to-definition) (`textDocument/definition`);
- [find references](#find-references) for a method
  (`textDocument/references`);
- [rename](#rename) of a local variable, a parameter or a block
  parameter within the open file (`textDocument/prepareRename`,
  `textDocument/rename`);
- [code actions](#code-actions): suppress a diagnostic on its line or
  in its file, open a rule's documentation, and write a method's
  inferred signature to `sig/`;
- positions counted in UTF-16 code units (`positionEncoding: "utf-16"`);
- cancellation: a request the editor cancels (`$/cancelRequest`)
  before the server reaches it is answered `RequestCancelled` without
  being run, and one an edit has made stale is answered
  `ContentModified`. A request already running finishes.

Still open:

- method rename, and a references code lens
  ([#3568](https://github.com/rigortype/rigor/issues/3568));
- baseline-aware code actions, such as "add to baseline"
  ([#2728](https://github.com/rigortype/rigor/issues/2728));
- type-aware semantic tokens
  ([#2729](https://github.com/rigortype/rigor/issues/2729));
- ERB templates in the editor
  ([#2731](https://github.com/rigortype/rigor/issues/2731)).

The full queue is the open
[`area:editor` issues](https://github.com/rigortype/rigor/issues?q=is%3Aissue+is%3Aopen+label%3Aarea%3Aeditor).

To request a feature or report an LSP issue, open a GitHub
issue with: the editor + version, the Rigor version
(`rigor version`), the LSP log (`--log=PATH`), and a minimal
reproduction.
