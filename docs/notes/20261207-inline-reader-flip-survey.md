# Inline-RBS reader flip: survey before ADR-141 WD7

Date: 2026-12-07. rbs 4.2.0, rbs-inline 0.14.0, engine at `origin/master` 70a9816e6 plus `tool/inline_reader_diff.rb`.
Grounding for the WD7 flip in [ADR-141](../adr/141-builtin-inline-rbs-reader-default.md); the earlier prototype
numbers are in [`20261206-builtin-inline-reader-prototype.md`](20261206-builtin-inline-reader-prototype.md).

Status: **measurement note.** A one-time record at the survey revisions in `rigor-survey/corpus.yml`
(generated 2026-11-18), not a gate. Re-run it with the commands below at an `rbs` bump or release prep.

## Verdict on the WD7 precondition

**Met.** The annotation-free corpora ADR-93 WD4 names (mail, kramdown, haml, liquid), and faraday,
concurrent-ruby, mangrove and gitlab's `app/models`, produce byte-identical `rigor check` JSON under the current
default and under a simulated flip (`default → flip`), apart from `stats.wall_seconds` and `stats.peak_rss_bytes`.
On all of them except gitlab `app/models` the same holds where the gem does not resolve (`nogem → nogem-flip`: the
flip newly auto-wires the plugin, WD5's widened population); gitlab ran `default → flip` only. The reader-facts tool
finds no contribution from either reader on any of them, gitlab `app/models` included.

The flip does move the three annotated projects, as ADR-141 expects: notices, and on projects without a covering
`sig/`, failed class builds (below, "Residual finding").

## What was measured

1. **Reader facts.** `tool/inline_reader_diff.rb` over every `.rb` file of each checkout, in place (it runs no
   engine and writes nothing).
2. **Engine output.** `rigor check --no-cache --no-baseline --format json` on a private APFS clone of each checkout
   (`cp -cR`, `.rigor/cache` and any `.rigor.yml` removed), one run at a time, under these arms:
   - `default`: this build as committed (unset `reader:` resolves to the gem);
   - `flip`: the same, with a `-r` preload that sets `Rigor::InlineRbsReader`'s `@builtin_default` to true in that
     process only. An `at_exit` line in each run's stderr confirms the implicit reader was `:builtin`;
   - `cfg-builtin` / `cfg-rbs-inline`: `.rigor.dist.yml` of a second clone with `- gem: rigor-rbs-inline` and
     `config: { reader: … }` (annotated projects only);
   - `nogem` / `nogem-flip`: as `default` / `flip`, with `InlineRbsReader.gem_available?` stubbed to false, so the
     auto-wire gate sees a standalone install without the gem. The `at_exit` line confirms `reader_available?` was
     false and true respectively.

   Diagnostics are compared by `[path, line, column, rule, severity, message]` after stripping the clone prefix;
   a notice is a `source-rbs-annotation-not-honoured` row.

```sh
# 1. reader facts (from the worktree)
nix develop --command bundle exec ruby tool/inline_reader_diff.rb --json tmp/diff-<p>.json ~/repo/ruby/rigor-survey/<p>
# 2. one engine arm (from the clone; RUBYOPT=-r<flip.rb> for the flip arm)
cd <clone> && BUNDLE_GEMFILE=<wt>/Gemfile bundle exec <wt>/exe/rigor check --no-cache --no-baseline --format json </dev/null
```

The flip preload is three lines:

```ruby
require "<wt>/lib/rigor/inline_rbs_reader"
Rigor::InlineRbsReader.instance_variable_set(:@builtin_default, true)
at_exit { warn "[flip] implicit reader: #{Rigor::InlineRbsReader.resolve(nil).reader.inspect}" }
```

## Reader facts (`tool/inline_reader_diff.rb`)

| Project | `.rb` files | Gem contributes | Built-in contributes | Gem only (files) | Built-in-new facts (files) | Gem-only facts | Built-in notices | Errors |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| herb | 407 | 145 | 136 | 9 | 13 (4) | 590 | 51 | 0 |
| sponsor-app | 355 | 105 | 105 | 0 | 0 | 92 | 43 | 0 |
| conference-app | 369 | 106 | 93 | 13 | 11 (6) | 142 | 54 | 0 |
| mail, kramdown, liquid, haml, faraday, concurrent-ruby, mangrove | 196, 63, 150, 100, 83, 345, 31 | 0 | 0 | 0 | 0 | 0 | 0 | 0 |
| gitlab `app/models` | 1,267 | 0 | 0 | 0 | 0 | 0 | 0 | 0 |

- **Every built-in-new fact is a gem defect.** All 24 are a singleton method made private by
  `private_class_method :name` or `private_class_method def self.x`, which the gem declares public, plus one
  `attr_writer` inside `class << self` (herb's `CSSInliner.inliner=`), which the gem declares on instances. Each
  was checked against the source. No wrong fact on the built-in side.
- **Files only the gem contributes.** 16 stand down whole on `@rbs!`, `@rbs! include`/`extend` or `@rbs inherits`,
  each with its notice. The other 6 (herb 5, conference-app 1) carry only a local-variable assertion
  (`x = [] #: Array[String]`): the gem's presence gate opts such a file in and renders an inferred-signature
  skeleton of every `def` plus literal-typed constants, and the built-in contributes nothing. Nothing written is
  dropped there, so there is no notice; what is lost is the gem's guess at constant types.
- **Gem-only facts** are mostly `X = Data.define(…)` / `Struct.new(…)` classes the built-in does not synthesize
  (ADR-141's documented notice), the stood-down files, ivars written in a position only the gem reads, and the
  public twins of the visibility corrections above.
- **Notices by kind** (tool counts, whole checkout): herb: `Data.define`/`Struct.new` not declared 38, syntax error
  7, file stood down 4, unused annotation 2. sponsor-app: syntax error 24 (13 of them a leading `#: T` above an
  `attr_*` line, which the gem also leaves untyped, silently, in the case checked), unused annotation 10 (an
  annotation above a `def` the reader does not attach it to; the cases checked sit in a `Data.define` block), `Data.define` not declared 9. conference-app: `# @rbs @ivar` outside the class body 33,
  file stood down 12, `module-self` without the colon 6, `Data.define` not declared 3.

## Engine output (`rigor check`)

| Project | Arms | Non-notice diagnostics | Notices | Failed class builds | Byte-identical |
| --- | --- | --- | --- | --- | --- |
| mail, kramdown, liquid, haml | default → flip; nogem → nogem-flip | 31, 7, 45, 4: equal | 0 → 0 | 0 → 0 | yes, all eight pairs |
| faraday, concurrent-ruby, mangrove | default → flip; nogem → nogem-flip | 3, 21, 2: equal | 0 → 0 | 0 → 0 | yes, all six pairs |
| gitlab `app/models` | default → flip | 655: equal | 0 → 0 | 0 → 0 | yes |
| herb (with `sig/`) | default → flip | 10 → 10, identical | 9 → 48 | 0 → 0 | no (notices only) |
| herb, `sig/` removed | default → flip | 13 → 12 (1 lost, 1 respelled; see below) | 9 → 48 | 30 → 46 | no |
| sponsor-app | default → flip | 728 → 724 (0 new, 4 lost) | 6 → 39 | 16 → 18 | no |
| conference-app | default → flip | 786 → 786, identical | 0 → 54 | 0 → 0 | no (notices only) |

- `cfg-rbs-inline` is byte-identical to `default`, and `cfg-builtin` to `flip`, on all three annotated projects,
  so the simulated flip is the configured reader. `nogem-flip` is byte-identical to `flip` on every project.
- On the annotated projects `nogem → nogem-flip` is "no plugin" against the built-in reader: herb 11 → 10
  non-notice, conference-app 787 → 786, sponsor-app 620 → 724 with the 16 → 18 builds. That is the
  ingestion WD5 adds for a project without the gem, not a regression of the flip.
- The 4 rows sponsor-app loses are `call.undefined-method` on `FormDescription` and `TitoTicketRetraction`, the
  two classes that stop building: quieter, not cleaner. herb without `sig/` loses a `def.return-type-mismatch` on
  `TemplateDependencies#guarded_locals` the same way, and one `call.argument-type-mismatch` changes only the
  spelling of an unresolved type (`Declaration` for `Herb::Engine::Slots::StateDirectives::Declaration`).

These match the prototype's sponsor-app (728 → 724, 16 → 18) and conference-app (786 identical) rows.

## Residual finding: a dropped `Data.define` fails the class that names it

Not a wrong fact, so not WD3's rule, but the largest cost of the flip on a project without `sig/`. The built-in
reader does not declare `X = Data.define(…)` or `X = Struct.new(…)` (with a notice), and a sibling annotation in
the same class still names `X`. `RBS::DefinitionBuilder` then raises `NoTypeFoundError` for the whole referencing
class, and every annotation in it is lost; `rbs.coverage.definition-build-failed` reports it. A file stood down for
`@rbs inherits` does the same to the classes that name it (herb's `Visitor::Stack`). Every one of the 16 extra
herb failures and both sponsor-app ones is `NoTypeFoundError` on such a name (`Resolved`, `RenderSite`, `Failure`,
`Entry`, `Declaration`, …).

Minimal repro (`.rigor.yml` with `paths: [lib]` and the plugin's `reader:` set, no `sig/`), checked on this build:

```ruby
class Catalog
  Item = Data.define(:name)

  #: () -> Array[Item]
  def items = []

  #: () -> Integer
  def size = 0
end

Catalog.new.size.upcase
```

Under `reader: rbs-inline` the last line reports `undefined method 'upcase' for Integer`. Under `reader: builtin`
it reports `… for 0`, beside the `Item = Data.define(…)` notice and `1 RBS class definition(s) failed to build:
Catalog. First failure: RBS::NoTypeFoundError on 'Item'`: the declared `Integer` is gone and body inference
answers instead, and a method whose body does not infer would read `Dynamic[top]`. The `Item = Data.define(…)` notice
currently ends "The file's other annotations are unaffected", which is the opposite of what happens here; the lane
fixing this finding covers that wording too. The gem path never hit this
because it synthesizes `Item`. Candidate fixes, for the coordinator: declare an opaque `class Item < Data end` (or
`< Struct[untyped]`) for a dropped constant, which is true if less precise, or let the missing-type stubbing cover
virtual buffers. Neither is attempted here. Superseded by [#3810](https://github.com/rigortype/rigor/pull/3810):
the built-in reader declares the class the gem synthesizes (`DataLike`), and a member-less skeleton of a stood-down file.
An inexact `Data.define` / `Struct.new` (`Data.define(*FIELDS)`), a generic or untagged-superclass class of a
stood-down file, and a name declared only inside `@rbs!` are still undeclared, and still fail the class that names
them.

## Addendum 2026-12-07: re-run on the flipped build (WD7)

Engine at `origin/master` bc4bf1099 plus the WD7 branch (`@builtin_default = true`, the run-level warning and
info line, `@rbs use` stand-down, the reader in the cache key); rbs 4.2.0, rbs-inline 0.14.0. Same clones and
method as above, four arms each: `preflip` (a preload sets `@builtin_default` back to false), `flip` (the build as
committed), and `nogem-preflip` / `nogem-flip` (the same with `InlineRbsReader.gem_available?` stubbed to false).
Each run's `at_exit` line confirmed the arm: `preflip` resolved `:gem`, `flip` and `nogem-flip` `:builtin`,
`nogem-preflip` none with `reader_available?` false.

**The precondition still holds.** mail, kramdown, haml, liquid, faraday, concurrent-ruby, mangrove and gitlab
`app/models` produce byte-identical normalised JSON on `preflip → flip` and on `nogem-preflip → nogem-flip`, and
all four arms of each are identical to one another (diagnostics 31, 7, 4, 45, 3, 21, 2, 655; no notice). gitlab
`app/models` now has the gem-unavailable pair too. `tool/inline_reader_diff.rb` finds no contribution from either
reader on any of the eight.

| Project | Non-notice, `preflip → flip` | File notices | Info line | Failed class builds | `nogem-flip` = `flip` |
| --- | --- | --- | --- | --- | --- |
| herb (with `sig/`) | 10 → 10, identical | 9 → 13 | 1: 4 files, `@rbs!` 3, `@rbs inherits` 1 | none → none | yes |
| conference-app | 786 → 786, identical | 0 → 51 | 1: 25 files, `@ivar` outside the body 33 (11 files), `@rbs!` 12, `module-self` 6 | none → none | yes |
| sponsor-app | 728 → 728, identical | 6 → 30 | none (no gem-only grammar) | 16 → 16 | yes |

- The flip no longer costs sponsor-app the 4 rows and 2 class builds above: #3810 declares the `Data.define`
  classes and the stood-down skeletons. herb without `sig/` was not re-run. sponsor-app's notices are all
  syntax-error and unused-annotation notices, which the info line does not count.
- `nogem-preflip → nogem-flip` remains "no plugin" against the built-in reader: herb 11 → 10, conference-app
  787 → 786, sponsor-app 620 → 728 non-notice rows with 23 → 16 failed builds.
- The info line prints in `nogem-flip` too: that arm stubs only the auto-wire gate, and the plugin still loaded
  the gem from the bundle, which is the condition the line checks.
- Reader facts: herb 145 gem / 140 built-in contributing files, 13 built-in-new facts (4 files); conference-app
  106 / 102, 11 (6 files); sponsor-app 105 / 105, none. The built-in-new counts equal the table above, the
  `private_class_method` and `class << self` writer gem defects; no wrong fact on the built-in side.

## Addendum 2026-12-07: re-run after the review fixes

The same arms and clones, on the branch after the review of #3813 (stood-down names declared, a generic one with its
tag's parameters and the rest by name only; `sig-gen` skips what the reader dropped; the pre-parse gate), plus
herb with `sig/` removed (`herb-nosig`), which the earlier addendum did not re-run.

- The eight annotation-free corpora: all four arms byte-identical to one another and to the previous `flip` output.
  That byte-identity is a property of these corpora, not a guarantee: a trailing comment that starts `#:` in prose
  (`def go(x) #: the go method`) was ignored by the gem and gets a notice from the built-in reader.
- herb, conference-app, sponsor-app: non-notice rows identical `preflip → flip` (10, 786, 728), failed class builds
  unchanged (none, none, 16), `nogem-flip` equal to `flip`, info line as before. Against the previous `flip`, only
  the stand-down notice's text changed (4 herb files, 12 conference-app files); sponsor-app is identical.
- herb without `sig/`: 30 class builds fail in every gem-loaded arm, `preflip` and `flip` alike, all from
  `Herb::Errors::Error`, which only `sig/` declares; none is new. Non-notice rows 13 → 12: the one lost is a
  `def.return-type-mismatch` on `guarded_locals` (`template_dependencies.rb:134`), an annotation in a file stood
  down for `@rbs!`, so the built-in reader does not read it; the stand-down notice says so. `nogem-flip` equals
  `flip`.

## Not measured

- An rbs older than 4.1, or the CI rbs-compat matrix. Every arm ran rbs 4.2.0.
- `test_paths` analysis and the `rigor` warm/incremental paths: every run was a cold `--no-cache` check of `paths:`.
- gitlab beyond `app/models`, and herb's `vendor/` (excluded by its configuration in every arm).
