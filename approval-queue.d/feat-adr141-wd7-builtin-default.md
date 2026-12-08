# The default-reader flip's run-level lines, cache key, stand-down skeleton and playground

- **PR:** [#3813](https://github.com/rigortype/rigor/pull/3813)
- **Issue:** [#2542](https://github.com/rigortype/rigor/issues/2542)
- **Class:** open-choice
- **Precedent:** [ADR-141](../docs/adr/141-builtin-inline-rbs-reader-default.md)
- **Decided:** 2026-12-07

## Background

The maintainer approved flipping the default inline-RBS reader to the built-in parser (ADR-141 WD7). The flip
also delivered two items WD1 and WD5 had deferred: the run-level warning for a plugin with no reader, and the
one info line totalling the gem-only grammar the built-in reader dropped. WD1 and WD5 name both but leave their
conditions, channel and wording open, and the flip raised two questions no WD answers: what keys the cache, and
which reader the browser playground runs.

The review of the flip found that a stood-down file's skeleton left out a generic class, a class with an untagged
superclass, an inexact `Data.define` and a name only an `@rbs!` block declares, so another file naming one failed that
class's build; and that `rigor sig-gen` wrote inferred types over annotations the built-in reader had dropped.

## Options and trade-offs

- **When the info line prints.** WD5 says "when the gem is resolvable and any such grammar was dropped". Read
  literally it also prints for a project that wrote `reader: builtin`, which chose the reader knowingly and already
  gets each file's notice. Printing only for an unset `reader:` keeps the line for the projects the flip moved.
- **What "resolvable" means.** `InlineRbsReader.gem_available?` asks RubyGems; the plugin's own load also finds the
  gem in the project's bundle (ADR-90). The line advises setting `reader: rbs-inline`, which works exactly when the
  plugin loaded the gem.
- **The line's channel.** A new rule id needs a catalogue row and documentation; the per-file notices already use
  `source-rbs-annotation-not-honoured`. The engine has no plugin-specific stream, so it asks any synthesizer that
  answers `#run_summary` and emits the answer at the configuration file.
- **The no-reader warning.** WD1 names `reader: rbs-inline` without the gem. An explicitly listed plugin with an
  unset `reader:` on an `rbs` older than 4.1 without the gem is also left with no reader, and the load-time `warn`
  this replaces covered it too.
- **The cache key.** The plugin entry already folds in the `rbs` and `rbs-inline` versions. An unset `reader:` writes
  the same configuration whichever reader the default picks, so the key relies on the engine source key to move
  with the flip. Folding in the resolved reader makes the key independent of that.
- **`@rbs use`.** The migration list names it, and WD5's gem-only list does not. The built-in parser reports it as
  a syntax error and drops it, so a short name it imported (`#: () -> Entry` under `# @rbs use Ledger::Entry`)
  resolves without it: to another class, a wrong fact ADR-141's rule forbids, or to none, a failed class build.
  Giving it the gem-only notice keeps the wrong fact; standing the file down as guard 5 does for `@rbs!` keeps its
  skeleton and loses its other annotations.
- **The playground.** It lists the plugin without `reader:`, so the flip moves it to the built-in reader. It could
  pin `reader: rbs-inline` to keep the gem's reading, or drop the gem from its two Gemfiles, which the built-in
  reader no longer needs.
- **A name the stood-down file cannot state.** Leave it out (the build of every class naming it fails); declare it
  with what the source shows (a wrong fact where `sig/` or the gem would say otherwise, which WD3 forbids); or
  declare it by name only. `class X < Data` with no members was rejected earlier for its false positives on `new`.
- **sig-gen and a dropped annotation.** A marker in the synthesized RBS, or reading the reader's notices, which
  would tie sig-gen to the plugin's notice text.

## Decision

- The info line prints only when `reader:` is unset and the plugin loaded the gem; it reuses
  `source-rbs-annotation-not-honoured` at the configuration file, through a `#run_summary` the engine asks any
  synthesizer for, and says how to keep the built-in reader without it.
- The warning covers every plugin left with no reader, as one `load-error` warning through `disclose_once`.
- The cache key folds in the resolved reader.
- A file using `@rbs use` was stood down (guard 5) here. That was replaced before release: the maintainer approved
  reading `@rbs use` on the built-in reader, and `approval-queue.d/feat-2542-rbs-use.md` records how it is read
  ([#3826](https://github.com/rigortype/rigor/pull/3826)).
- The playground follows the default: no `reader:`, and the `rbs-inline` gem stays in its Gemfiles, so pasted
  gem-only grammar gets the info line. Removing the gem is a dependency change left to the maintainer.
- ADR-141 records the info line, the warning and the cache key in its WD7 amendment, and `@rbs use` in its
  2026-12-08 amendment.
- A generic class in a stood-down file is declared with its tag's type parameters. The other names are declared
  by name only, with a new `%a{rigor:v1:opaque}` directive the engine adds to the synthesized type names, so they
  read as a synthesized stub does (untyped calls, no overlap test); `@rbs!` interfaces are empty and its aliases
  `untyped`. The cost is precision: a call on such a class is no longer checked (`count(Names.new).upcase`, a
  `Names < Array` with no tag, is no longer reported).
- `%a{rigor:v1:annotation-not-read}` marks a member whose annotation the reader dropped, and every member of a
  stood-down class; `rigor sig-gen` skips it as `sig.skipped.inline-not-read`.
- A prose trailing `#:` (`def go(x) #: the go method`) keeps its notice, though the gem ignored it, because the same
  text is a malformed annotation. The changelog and ADR say the annotation-free survey's byte-identity is a
  property of those corpora.

## To undo

Each is local to `plugins/rigor-rbs-inline/lib/rigor/plugin/rbs_inline.rb` or
`DiagnosticAggregator#synthesis_summary_diagnostics` and has its own example in
`spec/integration/plugins/rbs_inline_builtin_reader_spec.rb`. Reverting the flip alone is setting
`InlineRbsReader`'s `@builtin_default` back to false. Reading `@rbs use` instead of standing the file down
came later ([#3826](https://github.com/rigortype/rigor/pull/3826)); [`feat-2542-rbs-use.md`](feat-2542-rbs-use.md)
says how to undo it.

The opaque declarations are `Converter#opaque_class` and `#embedded_names` in
`plugins/rigor-rbs-inline/lib/rigor/plugin/rbs_inline/readers/builtin_reader/converter.rb`, read by
`RbsLoader#opaque_types`; the sig-gen skip is `Generator#inline_skip_reason`.
