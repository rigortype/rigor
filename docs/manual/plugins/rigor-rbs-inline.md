# rigor-rbs-inline

Ingests [rbs-inline](https://github.com/soutaro/rbs-inline)-shaped
comments (`# @rbs name: T`, `#: () -> T`, `# @rbs return: T`, attribute
`#:` casts, `# @rbs!` raw RBS, …) in your Ruby source and feeds the
synthesised RBS into the analysis environment — so a `# @rbs`
annotation Rigor would otherwise ignore becomes an enforced contract
that fires the same `argument-type-mismatch` diagnostics as a
hand-written `.rbs` file. The design is recorded in
[ADR-32](../../adr/32-rbs-inline-comment-ingestion.md).

It ships bundled in `rigortype` and is wired automatically whenever a
reader is available — on `rbs` 4.1 and newer always, on an older `rbs` when
the `rbs-inline` gem is installed
([ADR-93](../../adr/93-default-rbs-inline-ingestion.md),
[ADR-141](../../adr/141-builtin-inline-rbs-reader-default.md)). List it under
`plugins:` only to configure it (below) or to turn it off with
`enabled: false`.

> **Full guide.** The worked walkthrough — every supported annotation
> form, the magic-comment opt-in, the top-level-`def` caveat, and parse-
> failure handling — is
> [handbook chapter 7 — RBS and Extended](../../handbook/07-rbs-and-extended.md),
> § "Inline RBS in Ruby source". This page is the operational quick
> reference.

## What it does

A file is read when it carries an annotation; no magic comment is needed:

```ruby
class AscDesc
  # @rbs asc_or_desc: :asc | :desc
  def ascdesc(asc_or_desc) = asc_or_desc
end

AscDesc.new.ascdesc(:bad)   # error: argument type mismatch — expected :asc | :desc, got :bad
```

A file with no annotation, or with `# rbs_inline: disabled`, contributes
nothing. The synthesised RBS is cached per file (keyed on content SHA,
plugin id/version, config, the `rbs` and `rbs-inline` versions and the
reader in use), so an unchanged second run skips the parse.

| Rule | Severity | Fires when |
| --- | --- | --- |
| `plugin.rbs-inline.source-rbs-synthesis-failed` | info | rbs-inline could not parse a file; analysis falls back to no inline-RBS contribution and the diagnostic carries the upstream error |
| `plugin.rbs-inline.source-rbs-annotation-not-honoured` | info | an annotation parsed successfully but contributed nothing — the file's other annotations still apply. Eight causes: a member your `sig/` also declares where Rigor cannot tell which of the two is more precise (see [Precedence](#precedence)), the `# @rbs module-self: Foo` spelling (see below), a `#:` line whose type does not parse (see [Unparseable `#:` types](#unparseable--types)), a same-line `# @rbs %a{…}` whose method type does not parse (see [Same-line annotations](#same-line-annotations)), a `# @rbs name: T` parameter type that does not parse (see [Unparseable `# @rbs name:` types](#unparseable--rbs-name-types)), an `@rbs`-prefixed tag the gem does not recognise (see [An unrecognised tag after `@rbs`](#an-unrecognised-tag-after-rbs)), a `# @extrbs` line Rigor could not read (see [`@extrbs` lines](#extrbs-lines)), and, under `reader: builtin`, a construct that reader drops (see [`reader`](#configuration)) |
| `plugin.rbs-inline.load-error` | warning | the plugin has no reader, so it reads no annotation in the run: `reader: rbs-inline` without the `rbs-inline` gem, or an `rbs` older than 4.1 without it (see [`reader`](#configuration)). Once per run, at your configuration file |
| `rbs.coverage.inline-rbs-dropped` | warning | the RBS rendered from an annotated `.rb` file does not parse (for example `reader: rbs-inline` rendering a `Struct` constant as `class SS < Struct[]`), or it declares a name another signature source already declares. Every annotation in that file is then dropped. Named once per run at your configuration file, with the file and the RBS error |
| `rbs.contradicting-signature` | error | an inline declaration contradicts the `sig/` declaration of the same method, or an inline `%a{rigor:v1:…}` refinement is outside its own declared type (see [Precedence](#precedence)). A core rule rather than the plugin's own, so it carries no `plugin.rbs-inline.` prefix |

## Precedence

When a method is declared **both** in `sig/` and by an inline
annotation, Rigor **compares the two**, position by position — each
parameter, the return type, a block's parameters and return — and
exactly one of them binds. Every other annotation in the file still
binds either way, and the class keeps its method surface.

```ruby
# lib/demo.rb                          # sig/demo.rbs
class Demo                             # class Demo
  # @rbs dir: :asc | :desc             #   def order: (Symbol dir) -> void
  def order(dir) = nil                 #   def shared: (String) -> Integer
                                       # end
  # @rbs (Integer) -> String
  def shared(v) = v.to_s
end
```

- **One refines the other: the more precise one binds, silently.**
  `:asc | :desc` is a subtype of `Symbol`, so `Demo#order` takes the
  inline contract and `order(:up)` is an argument-type error, where
  the `.rbs` alone let it pass. The merge takes the narrower type in
  every position, parameters included, on purpose: both declarations
  are yours, and the narrower one is what you stated. `String` in
  `sig/` beside `non-empty-string` inline reads as `non-empty-string`.
  `untyped`, `void` and `top` are consistent with anything and say the
  least, so `sig/`'s `-> untyped` beside an inline `-> void` is quiet.
  Identical declarations — what `rigor sig-gen` writes for an annotated
  method — are quiet too. The inline side binds only if the `.rbs`
  member loses nothing by it: the same visibility, and every
  annotation it carries (a predicate, an assertion, an effect
  envelope) also on the inline one.
- **They contradict: an error, and the `.rbs` binds.** If `Demo#shared`
  took a `::String` in `sig/` and an `::Integer` inline, no value would
  be both, so the run would report
  [`rbs.contradicting-signature`](../04-diagnostics.md#rule-rbs-contradicting-signature)
  at the `sig/` line, naming the annotated file. Spelled `String` and
  `Integer`, as in the example, the pair is undecided instead (below). Positional counts that
  cannot meet, or a keyword one side requires and the other cannot take
  in any form, contradict the same way. The error needs a proof, and
  only Ruby core or stdlib classes written absolutely (`::String`,
  `::Integer`) give one, read from their RBS hierarchy. A module such
  as `Comparable` never counts, since any class may include it; nor
  does a class of your own (your `sig/` may omit the superclass Ruby
  gives it), a gem's class, a relative name such as plain `String`
  (it may be your own `App::String`), an optional or rest parameter
  (a call may leave it out), or a block's parameters (the body may
  never yield). A stale generated signature is the usual cause:
  regenerate it, or fix the annotation.
- **Rigor cannot tell: the `.rbs` binds, with an `:info`.** When a
  position names a type alias, an interface, `self`, a type variable,
  or a relative class name your project also declares, when Rigor
  cannot prove two types disjoint (a subclass relation such as
  `Integer` against `Numeric` included), when the parameter lists are shaped
  differently but overlap, when the overloads do not pair one to one
  (they are paired by what they declare, not by their order), or when
  each side is more precise somewhere, the inline signature is dropped
  and reported as
  `plugin.rbs-inline.source-rbs-annotation-not-honoured`, naming the
  member and the `.rbs` that bound. Make one a refinement of the
  other, or delete one, to settle it.

`rigor sig-gen --write` produces this overlap on purpose: by default it
copies each inline declaration into `sig/`, so the generated signature
is the complete contract a gem ships. An identical copy is quiet, as
above. When an inline annotation later disagrees with its copy,
`rigor sig-gen --write` and `--check` refuse the method and exit `1`
until you make the two agree or pass `--overwrite`, which replaces the
`sig/` member with the inline declaration. A project whose Steep reads the same
annotations sets `sig_gen.inline_declared: skip` instead
([handbook chapter 11](../../handbook/11-sig-gen.md#methods-declared-inline)).

A `%a{rigor:v1:return: …}` or `%a{rigor:v1:param: …}` refinement on an
inline annotation must also share values with its own declared type:
`# @rbs %a{rigor:v1:return: positive-int} () -> ::String` is reported as
`rbs.contradicting-signature` at the annotated file (the same proof rule
applies, so `-> String` without `::` is left alone).

There is no upstream rule to defer to: rbs merges an inline `.rb`
declaration and a `.rbs` one into a single class entry and ranks
neither, so Steep reports the same overlap as a signature error and
the class fails to build. Rigor keeps the reporting and drops the
degradation ([ADR-112](../../adr/112-extrbs-comment-channel.md) WD5,
which replaced [ADR-32](../../adr/32-rbs-inline-comment-ingestion.md)
WD13's "the `.rbs` always wins") — left to collide, one duplicated
method costs the class every other method, and each call on it, real
methods and typos alike, reads `Dynamic[top]`.

Two overlaps this does **not** cover: a `.rbs` that collides with
*bundled* RBS (Ruby core, stdlib, a gem's signatures) is quarantined
file-by-file instead, reported as `rbs.coverage.quarantined-signature`;
and two `.rbs` files declaring the same member still fail the class's
definition build and surface as `rbs.coverage.definition-build-failed` —
neither side of that pair is more reviewed than the other, so there is
nothing to prefer.

## Which inline-RBS dialect Rigor reads

There are two implementations of inline RBS: the `RBS::InlineParser` built
into `rbs` 4.1 and newer, which this plugin runs by default, and the
[`rbs-inline` gem](https://github.com/soutaro/rbs-inline), which it runs under
`reader: rbs-inline` (see [Configuration](#configuration)). **By default
Rigor reads the built-in parser's dialect**
([ADR-141](../../adr/141-builtin-inline-rbs-reader-default.md)); on an `rbs`
older than 4.1 it reads the gem's, where the gem is installed.
They overlap almost entirely — `#:`, `@rbs` method types, `def self.`,
instance-variable annotations, `@rbs skip` all behave identically — but they
are not the same grammar, and one difference bites in practice:

| you write | built-in reader (default) | `reader: rbs-inline` |
| --- | --- | --- |
| `# @rbs module-self: Comparable` | yes — the spelling in rbs's own `docs/inline.md` | **no** |
| `# @rbs module-self Comparable` | **no** | yes |

Rigor reports the form a reader drops as
`plugin.rbs-inline.source-rbs-annotation-not-honoured` rather than dropping it
in silence. Constructs the gem supports and the built-in parser does not —
`@rbs generic T`, `@rbs!` embedded RBS blocks, `@rbs inherits`,
`@rbs override`, an `# @rbs %a{…}` on its own line — are dropped with that
notice by the default reader (the list is under [`reader`](#configuration));
set `reader: rbs-inline` to read them with the gem. When the gem is installed
and `reader:` is unset, a run that dropped any of them also reports one
`:info` line at your configuration file with the counts.

## Same-line annotations

An `%a{…}` annotation can sit on the same line as a method type:

```ruby
class Reader
  # @rbs %a{rigor:v1:return: non-empty-string} () -> String
  def title = "x"

  #: %a{pure} () -> String
  def label = "x"
end
```

This is the spelling the built-in parser and Steep's inline mode accept. The
gem itself does not: it keeps the annotation and drops the method type in the
`@rbs` form, and drops the whole `#:` line. Rigor splits the line back into the
annotation and the method type before the gem's writer runs, so both apply, as
they do when the annotation has a line of its own
([ADR-32](../../adr/32-rbs-inline-comment-ingestion.md) WD11). The gem's own
`rbs-inline --output` is unchanged and still drops them.

When the method type after the annotations does not parse, nothing is split:
the method types as if no signature had been written, and Rigor reports it — a
`#:` line under [Unparseable `#:` types](#unparseable--types), and an `@rbs`
line as `plugin.rbs-inline.source-rbs-annotation-not-honoured` naming the line
and the text it could not read.

## Unparseable `#:` types

A `#:` line whose type does not parse as RBS is dropped — the signature never
applies, and the method types as if the line had never been written, not
merely as if its type were wrong:

```ruby
class BadRefProbe
  #: (finite-float) -> String
  def show(f)
    f.to_s
  end
end
```

`finite-float` is a [Rigor refinement](../16-rbs-extended-annotations.md)
name, not an RBS type, and does not belong in an ordinary type position.
Rigor reports the drop as
`plugin.rbs-inline.source-rbs-annotation-not-honoured`, naming the line and
the text that failed to parse, rather than leaving `show` silently `untyped`
with no diagnostic anywhere. The `# @rbs name: TYPE` tag form of the same
mistake is a different failure shape — see the next section.

## An unresolvable type name in `# @rbs`

Naming a Rigor refinement (or any other unresolvable name) where an RBS type
belongs in the `# @rbs name: TYPE` tag form does not drop silently the way
`#:` does — it takes the whole class down:

```ruby
class ProbeZZ
  # @rbs g: finite-float
  def probe(g)
    g.to_s
  end
end
```

Upstream's own type parser truncates `finite-float` to `finite` (a hyphen
cannot continue an RBS type name) before this ever reaches Rigor, so `finite`
is the only token that reaches `RBS::DefinitionBuilder` — and it names no
loaded type, so the build for the WHOLE class fails
(`RBS::NoTypeFoundError`). `probe`, and every other real method on `ProbeZZ`,
reads `Dynamic[top]`. This surfaces as
`rbs.coverage.definition-build-failed`, naming the token and, when it is the
truncated head of a registered refinement name, the `%a{rigor:v1:…}` spelling
that IS valid today (see
[RBS::Extended annotations](../16-rbs-extended-annotations.md)).

## Unparseable `# @rbs name:` types

A bounded or parameterised refinement — `Integer[1..10]`, `non-empty-array
[Integer]` — does not truncate at a hyphen the way `finite-float` does, so it
does not take the whole class down. In a `# @rbs name: TYPE` position it
leaves the parameter untyped instead, silently:

```ruby
class BoundedProbe
  # @rbs n: Integer[1..10]
  def probe(n)
    n
  end
end
```

The gem's grammar makes the colon-and-type optional on this annotation, so a
`TYPE` it cannot parse leaves the parameter's name recorded and its type
unset rather than raising — indistinguishable downstream from a parameter
nobody annotated at all. Rigor reports the drop as
`plugin.rbs-inline.source-rbs-annotation-not-honoured`, naming the line and
the text that failed to parse, and points at the `%a{rigor:v1:param:}`
spelling that carries a refinement like `Integer[1..10]` correctly (see
[RBS::Extended annotations](../16-rbs-extended-annotations.md)) — the same
advice the `%a{rigor:v1:…}` pointer above gives for the tag form.

## An unrecognised tag after `@rbs`

The gem recognises a comment as an `@rbs` annotation attempt as soon as it
sees the word boundary right after `@rbs` — which matches a hyphen, not only
whitespace or end-of-line:

```ruby
class TagProbe
  # @rbs-ext return: non-empty-string
  # @rbs return: String
  def name
    "x"
  end
end
```

`# @rbs-ext …` is inside that net, but nothing in the gem's grammar
recognises `-ext`, so the gem gives up on the whole paragraph and folds it
back into an ordinary comment — the neighbouring `# @rbs return: String`
line still binds, but the `@rbs-ext` line contributes nothing and, before
this, said nothing either. Rigor reports the drop as
`plugin.rbs-inline.source-rbs-annotation-not-honoured`, naming the line and
the comment text — without implying `@rbs-ext` is a recognised tag of any
kind. A comment that merely mentions `@rbs` in prose, or one that opens with
a tag not starting with `@rbs`, is outside the gem's detector and stays
silent. `# @extrbs …` is Rigor's own tag, read as the next section says.

## `@extrbs` lines

Rigor reads a `# @extrbs` comment above a `def` as a type source
([ADR-112](../../adr/112-extrbs-comment-channel.md)); the forms and what
each means are in
[RBS::Extended annotations](../16-rbs-extended-annotations.md#the-extrbs-comment-what-rbs-cannot-spell-stated-once).
The plugin attaches each line to the synthesized member as the
`%a{rigor:v1:…}` annotation it means, and declares the plain type when
no `@rbs` / `#:` line states it. A plain-RBS `@extrbs` type is declared
through RBS as the `@rbs` line would be, so its class names resolve as
there; only a lowercase alias or `_Interface` the file cannot see sends
it to the engine as the annotation instead. One beside an `@rbs` / `#:`
line for the same slot is not read, because the neighbour binds. The
gem itself reads the line as an ordinary comment, so this needs no magic
comment. A file is synthesized for an `@extrbs` line above a `def` in
one of the forms Rigor reads; prose that merely starts with `# @extrbs`,
or a `name: T` line naming no parameter, does not opt a file in.

A line it cannot read contributes nothing and is reported as
`plugin.rbs-inline.source-rbs-annotation-not-honoured`, naming the line:

```rb
class Reader
  # @rbs return: String
  #  @extrbs return: non-empty-string   # indented past one space: reported
  def name = "x"
end
```

rbs-inline continues an `@rbs` annotation onto a following line that is
indented further than its tag, so the second line above belongs to the
`@rbs return:` annotation and would otherwise vanish. Write it as
`# @extrbs …`, first in the block.

Both readers (see [`reader`](#configuration)) read `@extrbs` lines with the
same rulings. The built-in parser reads the absorbed line above as part of the
`@rbs return:` type, which then fails to parse, so under `reader: builtin` that
`@rbs` line is reported as dropped too.

## Configuration

```yaml
plugins:
  - gem: rigor-rbs-inline
    config:
      require_magic_comment: false  # default
      reader: rbs-inline            # unset: the built-in reader on rbs 4.1 and newer
```

- **`require_magic_comment`** (default `false`) — when `false`, a file is
  processed when it carries an annotation
  ([ADR-93](../../adr/93-default-rbs-inline-ingestion.md) WD1). Set `true`
  to process only files carrying `# rbs_inline: enabled`.

- **`reader`** (omit it for the default) — which reader turns the comments into declarations: `builtin` (the
  parser inside `rbs` 4.1 and newer) or `rbs-inline` (the upstream gem). Unset, Rigor picks the built-in reader
  on `rbs` 4.1.0 and newer, else the gem when it is installed, else none
  ([ADR-141](../../adr/141-builtin-inline-rbs-reader-default.md) WD1). `reader: builtin` on an older `rbs`
  fails the plugin's load with a message naming the reason. A plugin left with no reader — `reader:
  rbs-inline` without the gem, or an older `rbs` without it — reads nothing and reports one
  `plugin.rbs-inline.load-error` warning at your configuration file. The built-in reader declares nothing it
  cannot place correctly; what it drops, it reports as a
  `plugin.rbs-inline.source-rbs-annotation-not-honoured` notice:
  - Grammar only the gem reads: `@rbs override`, `# @rbs module-self Foo` without the colon
    (the colon spelling `module-self: Foo` is read), an `# @rbs %a{…}` on its own line, a `#: T -- note`, and
    an `# @rbs @ivar: T` outside the class body.
  - A file that uses `@rbs generic`, `@rbs!` or `@rbs inherits` has its method, attribute and
    constant annotations dropped, because a type parameter, declaration or superclass left out
    would break or misstate the whole class. Its modules and classes are still declared, without members, so
    that an annotation in another file that names one of them resolves: a class with an `@rbs generic` tag
    with the tag's type parameters (`class Box[T]`), a class whose superclass an `@rbs inherits` tag above it
    names with the tag's type arguments (`# @rbs inherits Array[String]` above `class Names < Array`), and its
    `Data.define` / `Struct.new` classes (below). A class whose code writes a superclass no such tag names,
    and the classes, modules, interfaces and type aliases an `@rbs!` block declares, are declared by name
    only, so a call on one reads as untyped. `rigor sig-gen` writes nothing for the file's methods
    (`sig.skipped.inline-not-read`).
    Known limits, because the reader reads one file and not `sig/`: a class with no `@rbs generic` tag
    that `sig/` declares generic (`class Foo[T]`) is declared without type parameters, and the build of
    that class and of every class naming `Foo[…]` fails
    ([#3812](https://github.com/rigortype/rigor/issues/3812)).
  - `# @rbs use Ledger::Entry` is read where the gem finds it, and the file's names resolve through it; a
    stood-down file keeps its imports. A tag whose clauses are not `Name`, `Name as Alias` or `Namespace::*`,
    comma-separated, declares nothing for its file, with a notice, since
    which names it imports is unknown. Some such tags the gem does read: clauses with no comma between them (`Ledger::Entry Ledger::Line`, or a continuation line without one), a trailing `,`, `.` or `?`, `, -- note`, a space inside a name. Write
    them in the form above, or set `reader: rbs-inline`; what follows the last clause after a space (`-- note`, `# remark`) is ignored, as the gem ignores
    it. As on the gem path, an import of a name nothing declares fails the build of the class whose annotation
    writes it, like a misspelled type.
  - New with this reading, and the same under either reader: `rigor sig-gen` writes an imported name, in a type
    and in a `rigor:v1:` payload, as the absolute name it resolves to (`::Ledger::Entry`), since `sig/` has no
    import of its own. Where it cannot resolve one, it writes nothing for the member and reports
    `sig.skipped.inline-import-unresolved`: under a wildcard (`# @rbs use Ledger::*`) in a run over only some
    of the project's files, which may not see what the wildcard imports, and in a payload that quotes a literal.
  - Beside a trailing `#: T` on an endless `def`, which it does not read (below), an `@extrbs` line for the
    return is read as standing beside a neighbour: a refinement is attached, and no return is declared.
  - Inside `class << self`, a `def` and an `attr_*` are declared on the class; an `include`, a constant, a
    nested class or a `def self.x` there, and anything inside `class << obj`, is dropped.
  - A `def`, an `attr_*` or a mixin inside a block that runs with another `self` (`instance_eval`,
    `instance_exec`, `class_eval` on a receiver other than `self`, `class_methods`, `refine`, `Class.new`) is
    dropped; a nested `class` or constant there is still declared.
  - A trailing `#: T` on an endless `def` (`def x = 1 #: Integer`) is not read; write the type above the `def`.
  - A trailing comment that starts `#:` but is prose (`def go(x) #: the go method`) does not parse and gets a
    notice; the gem ignored it.
  - A constant whose type is not written or a literal is not declared. `X = Data.define(…)` and
    `X = Struct.new(…)` are the exception: they are declared as the gem declares them, a class with a reader
    (`Data`) or accessor (`Struct`) per literal-symbol member, typed by a `#: T` on its line, and `new`. One
    whose members are not all literal symbols (`Data.define(*FIELDS)`, `Struct.new("Name")`, a non-literal
    `keyword_init:`) is declared by name only, so its members and `new` read as untyped, and says so
    (outside a stood-down file): declare it in an `.rbs` file to type them.
    Known limit: when `sig/` declares the same name as a constant (`Item: untyped`), the declared class
    conflicts with it and the whole file's inline RBS is dropped, every annotation in it lost, with no
    diagnostic, only a line on stderr ([#3811](https://github.com/rigortype/rigor/issues/3811)).
  - A doc-style (`# @rbs name: T`) method whose parameters include a destructuring pattern or `...` is
    declared with an unchecked parameter list, `(?) -> T`.

  Set `reader: rbs-inline` to keep the gem's reading of a project that uses its grammar. With the gem
  installed and `reader:` unset, a run that dropped any of the gem-only grammar above also reports one
  `:info` line at your configuration file, counting each construct and the files it was dropped in; set
  `reader: builtin` to keep the built-in reader without it.

## Limitations

- **Top-level `def` produces no RBS.** Upstream rbs-inline emits nothing
  for a bare top-level `def` (verified against rbs-inline 0.14.0) —
  wrap the method in a `class` / `module`. This is an inherited upstream
  behaviour, not a Rigor limitation.
- **Parse failures fail soft.** A file rbs-inline can't parse is
  analysed as if it had no inline RBS (the `:info` diagnostic above
  records it); re-stamp the severity via `severity_profile:` to escalate.
- **`@extrbs` under `require_magic_comment: true`.** A file without
  `# rbs_inline: enabled` is skipped whole in that mode, its `@extrbs`
  lines included.
- **Runtime dependency.** The default reader needs only `rbs` 4.1 or newer,
  which Rigor already depends on. `reader: rbs-inline`, and any reader on an
  older `rbs`, needs the `rbs-inline` gem in your bundle; core `rigortype`
  does not depend on it.

## Plugin internals

The synthesizer, the `source_rbs_synthesizer:` manifest hook, and the
caching wiring are in the
[plugin's README](../../../plugins/rigor-rbs-inline/README.md). To write
a plugin, see [`examples/`](../../../examples/README.md) and the
[`rigor-plugin-author`](../08-skills.md) skill.
