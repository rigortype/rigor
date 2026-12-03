# A call whose positional count is not stated binds no type variable, and a trailing positional binds

- **PR:** [#3649](https://github.com/rigortype/rigor/pull/3649)
- **Issue:** [#3532](https://github.com/rigortype/rigor/issues/3532)
- **Class:** open-choice
- **Precedent:** [#3637](https://github.com/rigortype/rigor/pull/3637)
- **Decided:** 2026-12-04

## Background

3487-B3 makes `RbsDispatch::TypeVarBinding` ask `SlotLanding.fixed(strict: true)` where a call's arguments land
before it binds a method-level type variable from one. The design record says the two binding zips "land through
`SlotLanding.fixed(strict: true)` and decline on a splat". It does not say what "decline" covers, what else counts
as a splat, whether the trailing positionals the zip never reached should start binding, or what becomes of the
third zip in the file (`arguments_at_variable`), which the sites table lists as not driven. #3631 (3487-G1) noted
that `vt(1, *xs)` is a supply no adapter covers and left the choice to this slice.

## Options and trade-offs

- **A splat argument.** (a) Ask `SlotLanding.range` with the splat's interval and bind the slots whose index is
  the same at every count: precise for `lead("x", *ns)`, but the supply interval of a splat is the call side's
  question (`ArgumentShape`, out of #3487), and a variable named by two parameters would bind from one of them
  only. (b) Bind nothing for the whole call. Taken: a variable bound from part of its arguments is a wrong precise
  type, and `Dynamic[top]` is what the variable was before #303.
- **What else leaves the count open.** A forwarded `...` is the same as a splat. A keyword hash made only of
  `**splat`s, on an overload that declares no keywords, is one more positional value or none: `pair(1, **opts)`
  against `[T] (T, ?T) -> T` answered `1 | {}`. (a) Leave it, since the issue does not name it. (b) Floor it with
  the splat. Taken: it is the same defect in the same function, and leaving it would flip the sites rows to
  `sound` over a landing the site still guesses. A keyword hash with a plain pair (`k: 1`) is certain to land and
  still binds.
- **A count that is an arity error.** (a) Bind what the zip bound. (b) Bind nothing, which is what the kernel's
  strict mode answers. Taken: the call raises, and `call.wrong-arity` reports it either way.
- **Trailing positionals.** (a) Keep binding only `required + optional`, so the fix only removes bindings.
  (b) Bind the trailing positional the kernel lands. Taken: it is the issue's third row, the kernel states the
  index, and without it the sites rows keep 56 unanswered shapes each.
- **`arguments_at_variable`.** (a) Leave its own zip, which agrees on what it answers. (b) Route it through the
  same `each_landed` and keep its declines on a splat and on a trailing positional. Taken: no function in the file
  pairs parameters with arguments itself any more, and the only answer that moves is an arity error, which now
  declines. Lifting its trailing-positional decline would widen the shared value class rule and is not done.
- **The sites adapter.** With nothing unanswered, `compare_bindings` compares exactly. Taken: an unbound slot the
  kernel lands is now a disagreement, so a later regression that drops the trailing binding fails the row.

## Decision

The options marked "Taken". #3637 is the precedent in kind: the first consumer of the kernel made the same calls
for the block binder (the `Dynamic[top]` floor where the supply is not stated, the row flipped by the PR that
fixes the site).

The floors (splat, forwarding, keyword splat, arity error) answer what an unbound variable answered before the
argument-position rule existed, so they cannot add a diagnostic. The trailing binding is not a floor: it makes an
answer precise, and a precise answer can report. Review round 1 found it doing so. `[T] (*T, T) -> T` called as
`pick_last(:a, "s")` bound `T` to `"s"` alone and reported `to_proc` as undefined on a value Ruby may return as
`:a`. The reviewer found the same shape on the base for leading parameters (`[T] (T, *T)`, `[T] (T, k: T)`,
`[T] (Array[T], T)`, and core's `Module#private: [T < _ToStr] (T, T, *T)`).

- **A variable the overload names where the binder reads nothing** (the coordinator's ruling, false positives
  first). Such a variable stays unbound, for every landed slot, leading ones included: named in a rest, a keyword
  or a keyword rest; named inside a positional's type other than as a bare `T`, `singleton(T)` or the admitted
  `Range[T]`; or named by a positional of a read shape whose argument bound nothing (a `Dynamic[top]` argument
  among them, so `vt(1, any)` answers `Dynamic[top]`).
- **Two positionals that both bind.** The ruling's wording was "or in a second positional". Read literally it would
  unbind `[T] (T, T) -> T` called as `vt(1, "a")`, which answers `"a" | 1` and covers every value Ruby can
  return, and it would contradict the spec's "repeated occurrences union". (a) Unbind any variable named by two
  positionals. (b) Unbind only where one of them was not read. Taken, and flagged for the coordinator: (b) removes
  every repro of the finding and its base instances, and keeps the union where the binder read every occurrence.
  A positional of a read shape that no argument lands in (`[T] (T, ?T)` with one argument) does not unbind either.

The differentials over `lib`, the fixtures and rubocop-ast added and removed no row, before and after the guard.

## To undo

The partial-read guard is `TypeVarBinding.wholly_read` (`partly_read?` holds its three clauses). The floors are `TypeVarBinding.open_count?` (the splat, forwarding and keyword-splat cases, one clause each) and
the `strict: true` in `each_landed`. The trailing binding is the last arm of `each_landed`'s parameter lookup; the
sites adapter would need `exact: false` and an `unanswered: 56` pin back if it went. The parity rows
`type_var_optional_skipped`, `type_var_trailing`, `type_var_splat`, `type_var_arity` and
`singleton_optional_skipped`, and the `rescue-dropped` signature recorded over them, depend on these answers.
