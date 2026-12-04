# The open-includer-set scan reads a literal argument and RSpec's include matcher as no mixin call

- **PR:** [#3697](https://github.com/rigortype/rigor/pull/3697)
- **Issue:** [#3567](https://github.com/rigortype/rigor/issues/3567)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-05

## Background

ADR-136 WD3: a module's includer set is open when an `include`, `prepend` or `extend` names it on a receiver that is
neither a constant nor lexical `self`, or when such a call has a non-constant argument that could be it. R3 reads
this off every Ruby file of the corpus, specs included. Read literally, `expect(list).to include(item)` (a
receiverless `include` in an `it` block, with a local argument) opens every module of every project with an RSpec
suite, and `x.include(:a)` opens every module too. The ADR does not say what "lexical `self`" covers beyond a class
or module body.

## Options and trade-offs

- **Literal arguments.** Count them (every module opens on a symbol argument), or skip a symbol, string, number,
  array, hash, range, regexp, lambda, `nil`, `true` or `false`: Ruby raises on any of them, so no module can be
  mixed in by them.
- **RSpec's matcher.** Count it (every module open in most projects, so no call of a name a module defines is ever
  bound), or skip a receiverless `include(...)` whose value is another call's argument (directly, or through
  `.and` / `.or`): `Module#include` returns its receiver and is written as a statement. The cost is a real
  `foo(include(M))` in a class body, which nobody writes.
- **Lexical `self`.** A class or module body and `class << self` only, or also a block of `class_eval`,
  `module_eval`, `class_exec` or `module_exec` on a constant, which the discovery tables record as that constant's
  own mixin.

## Decision

Skip literal arguments and the matcher shape; count a `class_eval`-family block on a constant as lexical `self`.
Each keeps a call the tables record from opening a set, and none closes a set a real mixin call could open, except
the `foo(include(M))` shape above. The agreement spec pins that this reader and the definition reader name the same
modules on `h5`, `h6`, `h7`, `h7b` and `ty2`.

## To undo

`References::MixinScan::NOT_MODULES`, `MATCHER_JOINS` and `CLASS_EVALS`, with `spec/rigor/references/mixin_scan_spec.rb`
and the paragraph in `docs/internal-spec/language-server.md` § "References".
