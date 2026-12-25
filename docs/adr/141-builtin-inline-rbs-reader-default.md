# ADR-141 — The built-in `RBS::InlineParser` is the default inline-RBS reader; the `rbs-inline` gem is the explicit fallback

Status: **Accepted, 2026-12-06.**

Tracked in: #2542.

Grounding:
- [`docs/notes/20261206-builtin-inline-reader-prototype.md`](../notes/20261206-builtin-inline-reader-prototype.md) — the prototype measurements behind WD2–WD4.
- [`docs/notes/20260730-inline-rbs-parser-grammar-diff.md`](../notes/20260730-inline-rbs-parser-grammar-diff.md) — the rbs 4.1.0 grammar diff ADR-32 WD11 rests on. The prototype note spot-checks its decisive rows on rbs 4.2.0; it is not a re-run of the diff.
- A design consult with Claude Fable 5.2, and the maintainer's decision of 2026-12-06 that the built-in parser is the default and the gem is an explicit fallback, and the maintainer's acceptance of this ADR the same day.
- ADR-49 archetype: deliberative. Stakes: high. It changes the reader behind a default-wired plugin ([ADR-93](93-default-rbs-inline-ingestion.md)), and the reader decides which annotations become declared types.

## Context

[ADR-32](32-rbs-inline-comment-ingestion.md) WD11 kept the `rbs-inline` gem as the reader because the built-in `RBS::InlineParser` was not a superset: it misattributes `class << self` and drops four constructs (`@rbs generic`, `@rbs!`, `@rbs inherits`, visibility). [ADR-94](94-rbs-inline-reader-and-the-rbs-3x-floor.md) deferred the move on an rbs 3.x floor that WD11 later showed does not bind.

The maintainer's position is that rbs 4.x is the standard toolchain, rbs 3.x is a compatibility tier, and the parser shipped inside `rbs` is the one to follow. `rbs-inline` is a gem upstream calls a prototype ([soutaro/rbs-inline#9](https://github.com/soutaro/rbs-inline/issues/9)); every repair Rigor makes to its output is a local patch ([#2548](https://github.com/rigortype/rigor/issues/2548)).

The cost of following that position is in WD11 and unchanged on rbs 4.2.0: the built-in parser still declares an annotated `def` inside `class << self` as an instance method, with no diagnostic. That is a wrong fact in the environment, which [ADR-5](5-robustness-principle.md) ranks above a missed one.

## Decision

> **A reader may be the default only if every construct it cannot read correctly is dropped with a notice, never declared wrongly. The built-in parser becomes the default under that rule; the gem stays for the grammar the built-in lacks, chosen by configuration and never by a per-file guess.**

## Working decisions

**WD1 — Selection.** The plugin takes `config: { reader: builtin | rbs-inline }`. Unset, it resolves to `builtin` when the resolved rbs is 4.1.0 or newer (4.1 is where `def self.` support and the non-ASCII offset fix landed). The version is read from RubyGems, so the probe, which the auto-wire gate runs while the configuration loads, does not require `rbs`. This is "the built-in is available" everywhere below. Otherwise it resolves to the gem when that resolves, silently, which is today's behaviour, and to no reader (the plugin contributes nothing) when it does not. On rbs older than 4.1 the gem path therefore exists only where an `rbs-inline` release that accepts that rbs resolves (0.5–0.13 accept rbs 3.5 and later; 0.14 requires rbs 4); the CI rbs-compat matrix builds without `rbs-inline`, so that path is untested there. `reader: builtin` on an older rbs is a configuration error; `reader: rbs-inline` without the gem promotes today's load-time `warn` to a run-level warning. The manifest schema has no enum type, so the plugin validates the value in `initialize`.

> **Amended 2026-12-07 ([§ Amendment 2026-12-07 (WD7)](#amendment-2026-12-07-wd7--the-flips-run-level-lines-and-cache-key)).** The run-level warning covers every plugin left with no reader, an unset
> `reader:` on an older `rbs` without the gem included, and the load-time `warn` is gone.

**WD2 — The seam stays text.** `Synthesizer#call` delegates to `Readers::GemReader` (today's body, moved without a behaviour change) or `Readers::BuiltinReader`. Each reader owns its file read, Prism parse and byte scrubbing for now, because the scrubbing and the RDoc rewrite exist to repair the gem; what the two readers turn out to share is lifted into `Synthesizer` once the second reader exists. Both return the existing `nil | String | [:ok, text, notices] | [:error, message]`. `Readers::BuiltinReader` runs `RBS::InlineParser`, converts its declarations to standard `RBS::AST::*` nodes, and renders them with `RBS::Writer`. No `RBS::Source::Ruby` hook is added: `DefMember#annotations` is a constant `[]` that `Environment#resolve_type_names` rebuilds, so the `rigor:v1:` provenance, refinement and `@extrbs` annotations would have nowhere to ride, and member consistency, the incremental digest, sig-gen and the environment cache all consume the text. The per-file synthesizer cache key gains the `rbs` version and the `rbs-inline` version the plugin loaded, folded into that plugin's own cache entry (once per plugin, not per file). Neither moves the manifest version or the engine source key today.

> **Amended 2026-12-07 ([§ Amendment 2026-12-07 (WD7)](#amendment-2026-12-07-wd7--the-flips-run-level-lines-and-cache-key)).** The plugin's cache entry also folds in the reader it resolved to.

**WD3 — Guards: no wrong fact reaches the environment.** The converter indexes each node's enclosing scope with Prism, and applies:
1. `class << self`: the built-in has no singleton-class visitor, so everything inside is attributed to the enclosing class. A `def` is flipped to a singleton member, an `attr_*` to a singleton attribute; `include`, constants, nested classes, `def self.x` and `class << obj` are dropped, with a notice when an annotation was attached. Dropping the `def` instead loses its declared return. The guard stands down by itself if upstream starts emitting `:singleton`, and an unknown declaration class fails the file closed (ADR-32 WD6).
2. A constant with no annotation is never emitted as `untyped`. Upstream types `X = Data.define(...)` as `X: untyped`, which blocks stubbing `X` as a type name. (Amended 2026-12-07, [§ Amendment 2026-12-07](#amendment-2026-12-07--a-dropped-name-is-still-declared): `Data.define` / `Struct.new` with literal-symbol members is declared as the gem declares it.)
3. A doc-style parameter list upstream cannot represent (`def m((a, b), c)`, `def m(...)`) renders `(?) -> R`, never a wrong arity.
4. A trailing `#: T` on an endless `def` is silently unread upstream, so it gets a notice.
5. A file using `@rbs generic` or `@rbs!` is stood down whole: a leaked type parameter or alias name fails class builds. (Amended 2026-12-07, [§ Amendment 2026-12-07](#amendment-2026-12-07--a-dropped-name-is-still-declared): the classes and modules it can state exactly are still declared, without members.)
6. Visibility: upstream declares a `private` section, `private def` and `private :name` as public, silently, and a bare `module_function` leaks into later classes. The converter copies visibility from the Prism scope index onto the member, and a form it cannot resolve gets a notice rather than a public member.

**WD4 — What the gem path provided, rebuilt.** Provenance (defaulted versus written `untyped`) is read off the AST instead of through `default_type`, and a bare `def` renders `(?) -> untyped` with both `rigor:v1:inferred-*` annotations. The presence gate (ADR-93 WD1) contributes a file when any member carries an annotation, any non-RDoc diagnostic exists, or `@extrbs` is present. An RDoc directive is any `#:<word>:` comment, by the shape ADR-32's `RDOC_DIRECTIVE_COMMENT` matches (`#:nodoc:`, `#:stopdoc:`, `#:yields:`, `#:call-seq:`, ...), not a name list. `# rbs_inline: enabled/disabled` is two regexes copied from the gem. RDoc directives (`#:nodoc:`) need no source rewrite, because the built-in rejects them and leaves the method untyped; only their diagnostics are filtered out of the notices and the gate.

**WD5 — Autowire and notices.** ADR-93's autowire condition becomes "the built-in is available (WD1), or the gem resolves", using the existing no-load probe; the old method name stays as a delegate. Grammar only the gem reads (`@rbs generic`, `@rbs!`, `@rbs inherits`, `@rbs override`, the space spelling of `module-self`, own-line `# @rbs %a{}`) is dropped with an ADR-32 WD12 notice that names `reader: rbs-inline`. When the gem is resolvable and any such grammar was dropped, the run also prints one info line with the counts.

> **Amended 2026-12-07 ([§ Amendment 2026-12-07 (WD7)](#amendment-2026-12-07-wd7--the-flips-run-level-lines-and-cache-key)).** The info line prints only when `reader:` is unset, and "resolvable" means the
> plugin loaded the gem.

**WD6 — The gate.** A differential spec drives one fixture per construct from a table (the file count must equal the table), comparing normalized `(class, kind, member, type, visibility, rigor annotations)` tuples from both readers. Each row is `equal` (the tuples are identical, both non-empty), `builtin_notice` (the built-in's tuples are a subset of the gem's, so the construct is absent and never different, and the named notice was emitted) or `gem_defect` (the built-in's tuples equal an expected set written in the row, and the gem's differ). Rows cover every WD3 guard, parameter shapes (post-required, splat then required, keywords, block, destructure, `...`), nested relative names, and the `@extrbs` rows ([#3792](https://github.com/rigortype/rigor/pull/3792): opt-in file, the same-slot ruling, a misplaced line). Guards 1–3 also carry a mutation pin that asserts the raw upstream parser's tuples differ from the guarded output, so the guard is proven live and flips when upstream fixes it. A tool, `tool/inline_reader_diff.rb`, diffs the survey projects at rbs bumps and release prep; it is not CI.

**WD7 — Order.** The default flips in its own PR, last and revertible. Its precondition is a survey run in which the annotation-free corpora ADR-93 WD4 names stay byte-identical, because WD5 widens the wired population from "the gem resolves" to every rbs 4.1 install. The extraction of `Readers::GemReader` waits for #3792 to land.

## Rejected and deferred alternatives

| Alternative | Why not |
| --- | --- |
| Stay on the gem (ADR-32 WD11) | Ties the default dialect to a prototype upstream is retiring; rejected by the maintainer's standard-toolchain position. |
| Per-file automatic fallback to the gem | Removes the notice cost entirely, which is its strength, but a project's dialect would then depend on which constructs each file happens to use. The maintainer chose an explicit setting. Revisit if the notice volume in WD5 proves a real adoption cost. |
| An `env.add_source(RBS::Source::Ruby)` hook | The annotation carrier and four text consumers it would bypass (WD2). |
| Narrow the floor to rbs 4.x | ADR-79's range stands. On rbs older than 4.1 the plugin keeps the gem path where it resolves (WD1), and contributes nothing otherwise. |
| Drop the `class << self` defs instead of repairing | Loses the declared return type (the repaired fixture keeps `Integer`). |

## Consequences

- Every project on rbs 4.1 or newer is now ingested, standalone installs included, which retires ADR-93 WD3's residual. A project auto-wired today (it has the gem) sees annotations in gem-only grammar change from honoured to a notice until it sets `reader: rbs-inline`.
- On three survey projects with annotations, a prototype showed no new error or warning against the gem reader. The costs it showed are false negatives, failed class builds where WD3 guard 2 or 5 was missing, and notice volume.
- The reader depends on `RBS::InlineParser`, which upstream still labels experimental, so WD3's fail-closed rule is load-bearing.
- #3796 (post-required parameters dropped) does not reproduce on the built-in reader. The destructure and `(...)` cases are its sibling (WD3 guard 3).

## Amendment 2026-12-07 — a dropped name is still declared

Guards 2 and 5 dropped names that an annotation elsewhere could use, and an annotation naming an undeclared type fails `RBS::DefinitionBuilder` for its whole class (`NoTypeFoundError`), losing every annotation in it. The survey before WD7 ([`20261207-inline-reader-flip-survey.md`](../notes/20261207-inline-reader-flip-survey.md)) measured this as the flip's largest cost. Both guards now declare the name ([#3810](https://github.com/rigortype/rigor/pull/3810)):

- **Guard 2.** `X = Data.define(...)` and `X = Struct.new(...)` are declared as the class the `rbs-inline` gem synthesizes (`Readers::BuiltinReader::DataLike`): a reader or accessor per literal-symbol member, typed by a `#: T` on its line, and `new`. Both readers then declare the same facts (a WD6 `equal` row). Any other untyped constant is still not declared.
- **Guard 5.** A stood-down file declares a skeleton: its modules, the classes it can state exactly, and its `Data.define` / `Struct.new` classes, with no member, constant, alias or self-type its annotations write.
- **`@rbs inherits` in a stood-down file.** A class whose code writes a superclass is declared only when an `@rbs inherits` tag above it names that class, and then with the tag's type arguments. The reader now reads that part of the tag, which narrows WD5's "dropped with a notice" for `@rbs inherits`: it reads only the type arguments of a superclass the code already states, the file's other annotations stay unread, and the stand-down notice says the tag is not read in full.
- **Where the reader cannot state it exactly, it falls back to dropping it, with a notice.** (Superseded for the stood-down file by [§ Amendment 2026-12-07 (WD7)](#amendment-2026-12-07-wd7--the-flips-run-level-lines-and-cache-key): it declares those names, a generic one with its tag's parameters and the rest by name only.) A half-true declaration conflicts with a signature or misstates a call, where a missing one loses only the class that names it. So a stood-down file leaves out, with what they nest, a class or module with an `@rbs generic` tag (declared without its type parameters, it conflicts with an `.rbs` `class Box[T]`) and a class whose superclass the code writes with no matching tag (it may conflict with an `.rbs` superclass, or need type arguments: `< Array`). Guard 2 declares no `Data.define` / `Struct.new` whose members are not all literal symbols (`Data.define(*FIELDS)`, `Data.define("a")`, `Struct.new("Name")`, a non-literal `keyword_init:`), where the gem declares a `new` that takes no argument or a `Struct[]` RBS cannot parse. In a stood-down file such a constant, and any class or module nested in one it leaves out, gets no notice of its own: the stand-down notice says what was declared.
- **Known limits against `sig/`, which a reader of one file cannot see.** Each costs more than the drop it replaces, and the engine-side issue is its pointer. (1) A generic class is left out only when the source tags it `@rbs generic`: a stood-down class with no tag that `sig/` declares generic (`class Foo[T]`) is declared without type parameters, and the build of `Foo` and of every class naming `Foo[…]` fails (`GenericParameterMismatchError`; [#3812](https://github.com/rigortype/rigor/issues/3812)). The same conflict already met an ordinary annotated non-generic class against a generic `sig/` class. (2) A `.rbs` file that declares the name as a constant (`Item: untyped`) conflicts with the declared class, and the engine drops the file's whole virtual buffer, so every annotation in that file is lost with no diagnostic, only a line on stderr ([#3811](https://github.com/rigortype/rigor/issues/3811)).
- **Rejected: an opaque `class X < Data` with no members.** Core RBS declares `Data.new: () -> bot`, so `X.new(a, b)` reads as a wrong arity, and a `Struct` setter on a value typed `X` as an undefined method: false positives on correct code (measured on herb). Per-file alternatives (drop or `untyped` the naming members) miss a name from another file. The record is [#3810](https://github.com/rigortype/rigor/pull/3810).
- **Still undeclared:** a name declared only inside an `@rbs!` block. (Declared by name only since the WD7 amendment below.)

## Amendment 2026-12-07 (WD7) — the flip's run-level lines and cache key

The flip ([#2542](https://github.com/rigortype/rigor/issues/2542)) settled four points the working decisions left open.
The record is [#3813](https://github.com/rigortype/rigor/pull/3813).

- **WD1 — the warning.** A plugin that resolves to no reader reports one `load-error` warning at the configuration file,
  through the plugin's run-scoped disclosure: `reader: rbs-inline` without the gem, and an unset `reader:` on an `rbs`
  older than 4.1.0 without it. The second is reachable only through an explicit `plugins:` entry, since the auto-wire
  gate then finds no reader. The plugin no longer `warn`s at load time, which printed for every project without the gem,
  the ones the built-in reader serves included.
- **WD5 — the info line.** It prints only when `reader:` is unset and the plugin loaded the `rbs-inline` gem (from
  RubyGems or the project's bundle), and the built-in reader dropped grammar only the gem reads: `@rbs override`, the
  space `module-self`, an own-line `# @rbs %a{}`, a `#: … -- note`, an `# @rbs @ivar` outside the class body, or a file
  stood down for `@rbs generic`, `@rbs!`, `@rbs inherits` or `@rbs use` (`@rbs use` is read since the amendment of
  2026-12-08 below). It is one `:info` row at the configuration file, counting
  each construct and its files, read back from the run's synthesis notices so a cached synthesis counts. A project that
  sets `reader: builtin` has chosen the reader and gets each file's notice without the line, which says so.
- **WD3 guard 5 — `@rbs use`.** The built-in parser does not read the import (`# @rbs use Ledger::Entry`) and reports
  only a syntax error, so a short name another annotation writes (`#: () -> Entry`) would resolve without it, to
  another class or to none: a wrong fact or a failed class build. A file using `@rbs use` is stood down with guard 5's
  skeleton, as a file using `@rbs!` is. No survey project uses it outside a vendored gem. A guard-5 tag is a tag only
  when no `:` follows its keyword, so `# @rbs use: Symbol` is the parameter `use`, not the import. (Superseded by the
  amendment of 2026-12-08 below: the reader reads the tag.)
- **WD3 guard 5 — what the skeleton declares (review of [#3813](https://github.com/rigortype/rigor/pull/3813)).** A
  class another file names must not fail that file's class build, so the stood-down file now declares every class and
  module it holds. One with an `@rbs generic` tag gets the tag's type parameters (`class Box[T]`), which the reader can
  state exactly. A class whose superclass the code writes with no matching `@rbs inherits` tag, a `Data.define` /
  `Struct.new` whose members are not all literal symbols (in any file), and a class, module, interface or type alias
  an `@rbs!` block declares, are declared by name only: a class or module with the `%a{rigor:v1:opaque}` directive,
  which the engine reads as it reads a synthesized stub (a call on it is untyped and names it in no overlap test), an
  empty interface, and an alias to `untyped`. That states no fact the code does not (WD3), at the cost of the
  precision the source would have given the class: a call on an opaque class is no longer checked.
- **sig-gen and a dropped annotation.** A member whose annotation the reader dropped (a reported diagnostic on it or
  the comment above it, a trailing `#:` on an endless `def`), and every member of a class it marks not read (a
  stood-down file, a class guard 1 dropped an annotation from), carries `%a{rigor:v1:annotation-not-read}`.
  `rigor sig-gen` writes nothing for it and reports `sig.skipped.inline-not-read`, since a signature inferred from the
  body would overwrite what the author wrote, where the gem would have read it.
- **WD7's precondition is a property of the corpora measured.** The annotation-free corpora stayed byte-identical,
  but a project without annotations can still write a trailing comment that starts `#:` in prose (`def go(x) #: the go
  method`). The gem ignored it; the built-in reader reports it with a notice, which is kept because the same text is
  also a malformed annotation.
- **WD2 — the cache key.** The plugin's cache entry folds in the reader it resolved to. An unset `reader:` writes the
  same configuration whichever reader the build's default selects, so without it a flip of the default, or its revert,
  could serve the other reader's cached text wherever the engine source key does not move.

## Amendment 2026-12-08 — `@rbs use` is read

The maintainer approved reading `@rbs use` on the built-in reader ([#2542](https://github.com/rigortype/rigor/issues/2542)),
an exception to WD5's rule that grammar only the gem reads is left to `reader: rbs-inline`. The tag only changes how
names resolve, so standing the file down cost every other annotation in it for nothing the reader could not state. The
record is [#3826](https://github.com/rigortype/rigor/pull/3826).

- **What is read.** The tag where the `rbs-inline` gem 0.14.0's `AnnotationParser` finds one: any comment, own-line or
  trailing, at the head of an annotation paragraph, with the deeper-indented lines below it continuing the clause list.
  A tag line the gem reads as the continuation of an annotation above it (`#: () -> T` then `# @rbs use Foo`) is no tag
  there, and still stands the file down here. The clauses are a strict subset of the gem's grammar: `Name`,
  `Name as Alias` (both of one kind: class, type alias or interface name) and `Namespace::*`, with an optional leading
  `::`, comma-separated; what follows the last clause after a space and a character no clause holds (` -- note`,
  `--note`, ` # remark`) is ignored, as the gem's parser stops there. The reader writes them as one `use` directive per tag at the head
  of the file's RBS, as the gem's writer does, and drops the parser's syntax error on those lines, so the member the tag
  stands above is read. A tag opts a file in, as the gem's presence test counts it.
- **A tag it cannot read declares nothing for the file**, with a notice. Which names such a tag imports is unknown, so
  any short name in the file could bind elsewhere, the stand-down skeleton's included (an `@rbs inherits` type
  argument, a generic bound, a `Data.define` member's `#:` type): dropping only the tag, or keeping the skeleton, could
  each state a wrong fact. The gem writes some such tags as a `use` line RBS cannot parse, and the loader then drops
  the file's whole contribution too; others it reads as a valid `use` (clauses with no comma between them (`Ledger::Entry Ledger::Line`, or a continuation line without one), a trailing `,`, `.` or `?`, `, -- note`, a space inside a name),
  where this reader declares nothing. That difference is a known limit, not a grammar to widen: the notice names the
  tag, and RBS's own spelling reads on both readers. The notice is not counted in WD5's info line: it asks for a fix, not the gem.
- **A stood-down file keeps its imports** at the head of its skeleton, so the short names the skeleton writes resolve
  as in the source.
- **Resolution is RBS's.** A later clause importing the same short name wins, an import wins over a constant of the
  enclosing class, and a single clause naming a type nothing declares fails the build of the class whose annotation
  writes the name (`NoTypeFoundError`), as a misspelled type does; all three as on the gem path. A wildcard over a
  namespace nothing declares makes `RBS::Environment#resolve_type_names` raise `KeyError` (`UseMap#build_map` fetches
  the namespace's children), which took the whole environment down on either reader. The loader drops such a clause
  from inline sources before resolving: it imports no name, so no resolution changes.
- **`rigor sig-gen`** copies an inline declaration into `sig/`, where the file's imports do not reach, so it writes
  each name an import resolves as the absolute name RBS resolves it to (`Entry` under `use Ledger::Entry` is
  `::Ledger::Entry`), in member types, type-parameter bounds and the class names of a `rigor:v1:` payload alike. A
  wildcard resolves against the built environment, which holds every inline declaration only in a run over the whole
  project; in a run over some files, a relative name no clause resolves may still be one the wildcard imports, so
  the member is skipped as `sig.skipped.inline-import-unresolved` rather than written short. So is a member whose
  payload quotes a literal, which the rewrite does not tokenize. New for both readers: before, sig-gen copied the
  short name.
- **WD6.** A `use` clause is a fact of a file that declares something, and the `@rbs use` row is now `equal`.

## Amendment 2026-12-25 — a file that is not UTF-8

Upstream's comment reader raises on a comment in another encoding, prose included, which lost every annotation of the
file (#4245). The reader converts such a file to UTF-8 text for its own use (`Readers::BuiltinReader::Utf8Source`).

- **A name that is not ASCII is another name after the conversion.** The engine reads the file itself, under the file's
  encoding, so an annotation of the UTF-8 name binds to nothing there. An annotation that involves one is dropped with a
  notice.
- **Only the annotation is dropped.** A member with an ASCII name stays declared, untyped, and a class left without an
  ancestor is marked opaque, so nothing it answers is reported as undefined. A `def` or `attr_*` whose own name is not
  ASCII is left out. An alias of a class the file does not declare and a `Data.define` class stay declared by name,
  because a class whose annotation names an undeclared type does not build. A stood-down file follows the same rule.
- **A class whose name is not ASCII keeps its members' annotations**, for RBS elsewhere that uses the UTF-8 name. The
  file's own class does not read them, which a notice says.
- **Symbol literals are compared, not parsed by spelling.** Each literal of the converted text is checked against the same
  literal of the file, and rewritten where the two name something else, so every escape is covered at once.
- **The converted text must be the same program.** Encodings disagree on which characters are uppercase, so a local
  variable can become a constant, and the `/` after it a regexp. When the kinds, lines and children of the nodes of the
  two parses differ, the file is read unconverted, as before this amendment.

## Relationship to other ADRs

- [ADR-32](32-rbs-inline-comment-ingestion.md) — this ADR partially supersedes WD11's choice of reader: the built-in becomes the default under WD3.
- [ADR-93](93-default-rbs-inline-ingestion.md) — WD2's autowire condition changes (WD5); WD1's gate is rebuilt (WD4); WD3's residual is retired.
- [ADR-94](94-rbs-inline-reader-and-the-rbs-3x-floor.md) — this ADR partially supersedes its deferral (WD3): the migration it described is this ADR.
- [ADR-79](79-rbs-version-range-over-pinned-determinism.md) — the range this keeps.
- [ADR-112](112-extrbs-comment-channel.md) — `@extrbs` needs its own reader on the built-in path (WD6 rows).
