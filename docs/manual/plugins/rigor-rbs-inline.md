# rigor-rbs-inline

Ingests [rbs-inline](https://github.com/soutaro/rbs-inline)-shaped comments
(`# @rbs name: T`, `#: () -> T`, `# @rbs return: T`, `# @rbs!`, …) in Ruby
source and feeds the synthesised RBS into the analysis environment
([ADR-32](../../adr/32-rbs-inline-comment-ingestion.md)).

It ships bundled in `rigortype` and is enabled automatically whenever a reader
is available (`rbs` 4.1+ built-in parser by default, or the `rbs-inline` gem on
older `rbs`; [ADR-93](../../adr/93-default-rbs-inline-ingestion.md),
[ADR-141](../../adr/141-builtin-inline-rbs-reader-default.md)). List it under
`plugins:` only to configure it or set `enabled: false`.

> **Full guide:** [handbook chapter 7 — RBS and Extended](../../handbook/07-rbs-and-extended.md)
> § "Inline RBS in Ruby source".

## What it does

Annotated files are read automatically without a magic comment (opt out per file
with `# rbs_inline: disabled`):

```ruby
class AscDesc
  # @rbs asc_or_desc: :asc | :desc
  def ascdesc(asc_or_desc) = asc_or_desc
end

AscDesc.new.ascdesc(:bad)   # error: argument type mismatch — expected :asc | :desc, got :bad
```

Synthesised RBS is cached per file by content SHA, plugin version/config,
`rbs`/`rbs-inline` versions, and reader.

| Rule | Severity | Fires when |
| --- | --- | --- |
| `plugin.rbs-inline.source-rbs-synthesis-failed` | info | Reader failed to parse the file; falls back to no inline RBS |
| `plugin.rbs-inline.source-rbs-annotation-not-honoured` | info | An annotation parsed but contributed nothing (ambiguous `sig/` overlap, unsupported `module-self` spelling, unparseable `#:` / same-line `%a{}` / `@rbs name:`, unrecognised `@rbs-*` tag, unreadable `@extrbs`, or construct dropped by `reader: builtin`) |
| `plugin.rbs-inline.load-error` | warning | No reader available (`reader: rbs-inline` or `rbs` < 4.1 without the `rbs-inline` gem); reported once at the config file |
| `rbs.coverage.inline-rbs-dropped` | warning | Rendered RBS for a file fails to parse or collides with another source; entire file's inline RBS is dropped |
| `rbs.contradicting-signature` | error | Inline declaration contradicts `sig/` for the same method, or an inline `%a{rigor:v1:…}` refinement is disjoint from its own declared type |

## Precedence

When a method is declared **both** in `sig/` and inline, Rigor compares them
position by position (other annotations in the file still bind):

- **One refines the other:** the narrower type binds silently (e.g. `:asc | :desc`
  over `Symbol`, `non-empty-string` over `String`, `void` over `untyped`),
  provided the `.rbs` member loses no visibility or annotations (`rigor:v1:*`,
  `%a{pure}`). Identical copies (as written by `rigor sig-gen --write`) are
  silent.
- **They contradict:** fires
  [`rbs.contradicting-signature`](../04-diagnostics.md#rule-rbs-contradicting-signature)
  at the `sig/` line and binds the `.rbs`. Disjointness is proven only for
  absolute core/stdlib classes (`::String` vs `::Integer`) and incompatible
  required parameters.
- **Rigor cannot tell:** binds the `.rbs` and emits
  `plugin.rbs-inline.source-rbs-annotation-not-honoured` at `:info` (e.g. type
  aliases, interfaces, `self`, relative names like `String` vs `Integer`,
  overlapping parameter shapes, mismatched overloads, or each side narrowing
  different positions).

When `rigor sig-gen --write` / `--check` sees a changed inline annotation, it
exits `1` until you sync them or pass `--overwrite` (or set
`sig_gen.inline_declared: skip`; see
[handbook chapter 11](../../handbook/11-sig-gen.md#methods-declared-inline)).
Overlaps against *bundled* RBS quarantine per file
(`rbs.coverage.quarantined-signature`), and two `.rbs` files declaring the same
member still fail (`rbs.coverage.definition-build-failed`).

## Which inline-RBS dialect Rigor reads

`reader: builtin` (`RBS::InlineParser` in `rbs` 4.1+, default) and
`reader: rbs-inline` (the `rbs-inline` gem) share most syntax (`#:`, `@rbs`
method types, `def self.`, ivars, `@rbs skip`), with one common divergence:

| you write | built-in reader (default) | `reader: rbs-inline` |
| --- | --- | --- |
| `# @rbs module-self: Comparable` | yes | **no** |
| `# @rbs module-self Comparable` | **no** | yes |

Constructs only the gem supports (`@rbs generic`, `@rbs!`, `@rbs inherits`,
`@rbs override`, own-line `# @rbs %a{…}`) are dropped with
`plugin.rbs-inline.source-rbs-annotation-not-honoured` under `builtin`. When the
gem is installed and `reader:` is unset, Rigor also emits one `:info` summary
at your config file counting dropped gem-only constructs.

## Annotation failure shapes

- **Same-line `%a{…}` annotations** (`# @rbs %a{…} () -> String`,
  `#: %a{pure} () -> String`): supported by both readers (Rigor splits them
  before running the gem). Unparseable method types fall back to untyped and
  report `source-rbs-annotation-not-honoured`.
- **Unparseable `#:` types** (e.g. `#: (finite-float) -> String`): dropped and
  reported as `source-rbs-annotation-not-honoured` (`finite-float` is a
  [refinement](../16-rbs-extended-annotations.md), not plain RBS).
- **Unresolvable `# @rbs name: TYPE`** (e.g. `# @rbs g: finite-float`):
  upstream truncates at `-`, sending `finite` to `RBS::DefinitionBuilder`,
  failing the whole class build (`rbs.coverage.definition-build-failed`) with a
  hint to use `%a{rigor:v1:…}`.
- **Unparseable `# @rbs name: TYPE`** (e.g. `# @rbs n: Integer[1..10]`): the
  gem's optional type grammar leaves `n` untyped; Rigor reports
  `source-rbs-annotation-not-honoured` and suggests `%a{rigor:v1:param:}`.
- **Unrecognised `@rbs-*` tags** (e.g. `# @rbs-ext …`): the gem drops the
  paragraph into a plain comment; Rigor reports the unrecognised line as
  `source-rbs-annotation-not-honoured`.

## `@extrbs` lines

Rigor reads `# @extrbs` comments above `def` as `%a{rigor:v1:…}` annotations
(and plain RBS types when no `@rbs` / `#:` binds the slot) without requiring a
magic comment ([ADR-112](../../adr/112-extrbs-comment-channel.md)); see
[RBS::Extended annotations](../16-rbs-extended-annotations.md#the-extrbs-comment-what-rbs-cannot-spell-stated-once)
for syntax. Unreadable or mis-indented lines report
`source-rbs-annotation-not-honoured` (and under `builtin`, an indented line
absorbed into `@rbs return:` also drops that `@rbs` line):

```rb
class Reader
  # @rbs return: String
  #  @extrbs return: non-empty-string   # indented past one space: reported
  def name = "x"
end
```

Write `# @extrbs …` first in the comment block.

## Configuration

```yaml
plugins:
  - gem: rigor-rbs-inline
    config:
      require_magic_comment: false  # default
      reader: rbs-inline            # unset: built-in reader on rbs 4.1+
```

- **`require_magic_comment`** (default `false`): set `true` to process only
  files with `# rbs_inline: enabled`.
- **`reader`** (unset = `builtin` on `rbs` 4.1+, else `rbs-inline` gem if
  installed): set `builtin` or `rbs-inline`. Setting `builtin` on `rbs` < 4.1
  fails plugin load.

Notable `reader: builtin` behaviour (drops emit `source-rbs-annotation-not-honoured`):

- **Unsupported tags:** `@rbs override`, `# @rbs module-self Foo` (without `:`),
  own-line `# @rbs %a{…}`, `#: T -- note`, and `# @rbs @ivar: T` outside class
  bodies are dropped. Files using `@rbs generic`, `@rbs!`, or `@rbs inherits`
  drop their member annotations while keeping class/module/type-param
  declarations (`sig-gen` skips them with `sig.skipped.inline-not-read`; `sig/`
  type parameters still merge).
- **`# @rbs use`:** accepts `Name`, `Name as Alias`, and `Namespace::*`
  (comma-separated; trailing `-- note` / `# remark` ignored). `rigor sig-gen`
  qualifies imported names to `::Name` (or skips with
  `sig.skipped.inline-import-unresolved` on partial runs/wildcard payloads).
- **Scopes and endless `def`s:** inside `class << self`, `def` and `attr_*`
  apply; `include`, constants, nested classes, `def self.x`, `class << obj`, and
  methods inside `instance_eval` / `class_eval` / `refine` / `Class.new` are
  dropped. Trailing `#: T` on endless `def`s (`def x = 1 #: Integer`) is not
  read (put it above `def`); prose `#:` comments get a notice.
- **`Data.define` / `Struct.new` and constants:** untyped non-literal constants
  are skipped; literal-symbol `Data.define(…)` / `Struct.new(…)` are declared
  with `#: T` member types (non-literal forms are declared by name only). `[]`
  on such a class is accepted and its arguments are not checked. Note:
  if `sig/` declares the same constant name (`Item: untyped`), the conflict
  drops the file's inline RBS with a stderr line.
- **Files that are not UTF-8** (`# coding: iso-8859-1`): read when non-ASCII
  text is in the prose of comments only. A file still loses its annotations to a
  non-ASCII comment when its code or annotations have a non-ASCII name, string or
  type, when it holds an escape such as `\xE9`, `\u00E9` or `\1`, or when it uses
  `@rbs!`, `@rbs generic` or `@rbs inherits`. Save the file as UTF-8 to have it
  read.
- **Destructuring / `...`:** `# @rbs name: T` methods with destructuring or
  `...` parameters emit `(?) -> T`.

## Limitations

- **Top-level `def` produces no RBS** (inherited from `rbs-inline`); wrap in a
  `class` or `module`.
- **Parse failures fail soft** (`:info` diagnostic; escalate via
  `severity_profile:`).
- **`@extrbs` respects `require_magic_comment: true`** (files without
  `# rbs_inline: enabled` are skipped whole).
- **Runtime dependency:** default reader needs only `rbs` 4.1+; `reader: rbs-inline`
  (or `rbs` < 4.1) requires the `rbs-inline` gem in your bundle.

## Plugin internals

See the [plugin's README](../../../plugins/rigor-rbs-inline/README.md),
[`examples/`](../../../examples/README.md), and the
[`rigor-plugin-author`](../08-skills.md) skill.
