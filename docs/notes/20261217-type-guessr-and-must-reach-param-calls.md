# TypeGuessr's method-set inference, and a shadow probe for must-raise calls to user methods

**Status:** design spike, measured. Non-normative; [ADR-67](../adr/67-parameter-type-inference.md) carries the
decision this note feeds.
**Date:** 2026-12-17, Rigor `master` at `0204ccca2`.

## The question

```ruby
def up(x)   # x: Dynamic[top]
  x.upcase  #=> Dynamic[top]
end
up("a")     #=> "A"
up(1)       #=> Dynamic[top], no diagnostic
```

[TypeGuessr](https://github.com/riseshia/type-guessr) ([RubyKaigi 2026 talk](https://speakerdeck.com/riseshia/good-enough-types-heuristic-type-inference-for-ruby))
collects the methods called on a parameter, finds every class that defines all of them (`upcase` → `String`,
`Symbol`), and types the parameter from that candidate set. Could Rigor do the same?

## How TypeGuessr gets its answer

- The method index is built at runtime. A subprocess boots the project, calls `eager_load!` and
  `define_attribute_methods`, and scans `ObjectSpace` (`lib/type_guessr/runtime/server.rb`). ActiveRecord
  accessors and every other dynamically defined method are therefore in the index.
- `Object`'s instance methods are excluded from the method set; a set made only of them gives `untyped`.
- The output is mainly LSP hover. A zero-candidate set is reported as a possible `NoMethodError`, which needs an
  `open_receiver?` allowlist of its own. The author reports 10–20% of variables with exactly one candidate on
  large Rails apps, and calls diagnostics "hard".

## Why Rigor does not take the nominal guess

Rigor does not run the program ([ADR-0](../adr/0-concept.md)), so its index would be RBS plus a def scan. That
index misses definers, and a missed definer *shrinks* the candidate set. "Exactly one candidate" then gets more
frequent and more wrong. The [2026-07-06 WD2 spike](20260706-adr67-wd2-in-body-inference-design-spike.md)
measured the domain: about 10% of untyped parameters have two or more distinctive methods, and the most
promising of them are Rails model parameters whose distinctive methods are AR accessors no def scan sees.

By use:

- **Display only.** `String | Symbol` claims a closed world (no gem without RBS, no refinement, no delegator
  answers `upcase`). It would also make `annotate` show a type `check` does not use. A guess must never reach
  `sig-gen`, where it becomes a contract ([ADR-5](../adr/5-robustness-principle.md)). What is true by
  construction is the syntax: "`untyped`, calls `upcase`".
- **Feeding the body walk.** Every negative rule rooted at a guess would need ADR-67's WD6b guard, which leaked
  on the seventh corpus it met (#236). The protection credit it earns is circular (the WD2 spike, fact 3).
- **Rejecting callers.** That is ADR-67's rejected "treat an inferred param as declared" row, on weaker
  evidence than real call sites.

[ADR-130](../adr/130-interface-typed-values-dispatch-under-untyped-parity.md)'s `Type::Interface` removes the
2026-06-26 "no carrier" objection only. An anonymous `{upcase}` facet has no name and no member signatures, so
under ADR-130's parity it does nothing in the body, and `concrete_receiver?` counts no `Dynamic` as protected.
The representation the spec already reserves is the inferred capability role
([rigor-extensions.md](../type-specification/rigor-extensions.md)), not a nominal guess.

## Why `up(1)` is silent today

The call ladder re-types the body under the call's argument types
(`CallLadder::TopLevelDef.infer_top_level_user_method` → `ExpressionTyper#infer_user_method_return`).
`evaluate_body_with_returns` keeps the type and nothing else, and a memo hit skips the body. Rules read the
file walk's index, where `x` is `Dynamic[top]`. Inline, `1.upcase` reports `call.undefined-method`.

Running the rules over the re-typed body would not be safe. Under a literal-typed local the inline rule fires
through `y.class == String ? y.upcase : …`, a custom predicate, `[String, Symbol].include?(y.class)` and
`rescue NoMethodError`; only `respond_to?` was honoured. Those are rare inline and normal in a polymorphic
helper.

## The probe: calls that must raise

The reading closest to a proof: a method the body calls on a parameter on every path that completes the
earlier statements normally, judged against the argument the call site actually passes. It is not a proof.
It assumes each earlier statement returns normally and leaves the parameter's method table alone, and it
drops a parameter only on a meta call made *on* it (see § Reading).

1. **Summary, per def, memoised by def identity.** For each required positional parameter, the methods called
   on it as a bare receiver in straight-line position: the top-level statements of a plain `StatementsNode`
   body (a def-level `rescue`/`ensure` gives no summary), in evaluation order, up to the first statement that
   contains anything but calls, literals, `self`, constant reads and paths, local and ivar reads and writes,
   arrays, hashes, parentheses and interpolation. A block, `&.`, `&&`/`||`, any conditional, `return`, a
   receiverless `raise`/`fail`/`exit`/`exit!`/`abort`/`throw`/`loop`/`catch`, `binding` or `eval` ends the
   scan. A reassignment of the parameter, or a meta call on it (`extend`,
   `instance_eval`, `send`, `respond_to?`, `define_singleton_method`, …), drops that parameter from then on.
   A def with post parameters is skipped.
2. **Judgement, per call site of the file walk.** The ladder's three user-method rungs (top-level def,
   instance method, project singleton) resolve the def. For each summarised parameter whose argument is a
   plain positional, ask `UndefinedMethod.reports_call?` with the argument node and the argument's type in the
   caller's scope, the way `ArgumentType`'s interface check does (#3597). Every exemption the inline rule has
   applies: project `def`s on the class, `method_missing`, refinements, open receivers, plugins. Re-typed
   bodies (a scope with no `source_path`) and calls with no positional correspondence are not judged.
3. **A mutant stand-in.** For each literal argument that feeds a summarised parameter, the same question with
   the literal's class swapped as ADR-62's `type_swap` operator swaps it (String → Integer, Integer/Float →
   String; `lib/rigor/protection/mutator.rb`), extended to Symbol → Integer, which that operator does not
   mutate. Asked in process; no file is rewritten.

The probe was loaded with `RUBYOPT=-r` into `rigor check --no-cache --workers=0` and records only. Synthetic
controls fired on `up(1)`, `two(1, 2)` (`Integer#length`), `Box.new.wrap(3)`, `Box.make(4)` and
`mm(Object.new)`, and stayed silent on an `is_a?` early return, a `class ==` ternary, a def-level `rescue`, a
reassigned parameter and a project `def` reopening `Integer`.

## Results

Private `rsync` copies of the survey targets, configured paths; Rigor's own `lib` and `plugins/*/lib` in place.

| Target | Resolved user-method calls | Judged | Fires | Swap mutants | Killed |
| --- | ---: | ---: | ---: | ---: | ---: |
| kramdown | 1,250 | 31 | 0 | 0 | 0 |
| liquid | 1,305 | 18 | 0 | 0 | 0 |
| haml | 1,234 | 32 | 0 | 0 | 0 |
| mail | 4,880 | 43 | 0 | 0 | 0 |
| redmine | 18,761 | 152 | 0 | 38 | 0 |
| mastodon | 61,738 | 232 | 0 | 8 | 8 |
| Rigor `lib` | 571,558 | 2,672 | 1 | 23 | 6 |
| `plugins/*/lib` | 31,333 | 259 | 1 | 0 | 0 |

"Resolved" counts every ladder entry, re-typed bodies included; "judged" counts distinct file-walk call sites
with a non-empty summary and plain positional arguments. The probe took argument nodes from the raw argument
list while the ladder's types are shifted past a `send` selector, so at a `send(:m, …)` site it read the
selector as the first argument. Two such mutants (redmine `app/models/query.rb:1156`, Rigor
`lib/rigor/inference/statement_evaluator.rb:4628`) are dropped from the table; neither was a kill, and neither
fired. No target's test roots were analysed: every configuration lists only `lib` or `app` under `paths:`.

**Both fires are false positives**, of one shape. The argument's static type is a supertype, and the method is
defined on the runtime subclass:

- `plugins/rigor-rspec/lib/rigor/plugin/rspec/let_scope_index.rb:82`, `build_record(node, anchor)`. `node` is
  `Prism::Node` after `describe_call?(node)`, a custom predicate that guarantees a `Prism::CallNode`, and the
  body calls `describe_call.block`.
- `lib/rigor/inference/last_line/self_evidence.rb:145`, `segment(context)`. `context` is narrowed by
  `is_a?(Prism::Node)` only, and the body calls `declaration.constant_path`.

The inline rule has the same exposure; the file comments that it re-states `is_a?(Prism::CallNode)` to narrow
for `#block`. Across a call boundary, though, the caller cannot see which method the body needs, so the
workaround is not visible to them. A restriction to arguments whose exact class is known (a literal-valued
carrier) removes both fires and keeps every kill, because each mutant is a literal. That restriction was
applied after the fact and has not been run against a new target.

**The kills are real, and narrow.** All 14 are a literal swapped to `0` on a method `Integer` lacks, in two
defs: `deprecate_api('2022-03-30')` (mastodon, `date.to_datetime`, 8 String mutants) and
`add_declaration_sourced(:ivar, …)` (Rigor's `Scope`, `kind.to_sym`, 6 Symbol mutants). Master kills none of
them, because neither def has a signature. Under ADR-62's own operator, without the Symbol extension, the
count is 8 kills of 63 mutants (13%), all in the one mastodon def. Redmine's 38 mutants all feed parameters
whose summarised methods `Integer` also answers.

**Cost** was within 3 s on one run per arm, at a load average of about 8 (an `uptime` reading at the start):
Rigor `lib` 203 s with the probe and 205 s without; `plugins` 37 s and 34 s; mastodon 61 s and 60 s; the rest
within 1 s. One run per arm cannot separate a few percent from noise.

## Reading

- The probe's zero-false-positive gate failed as written: 2 fires, 2 false positives, 0 true positives in
  committed code. With the exact-class restriction the committed-code yield is 0, as expected for bugs that
  crash on first run.
- Its kill rate on literal type swaps is 14 of 69 with the Symbol extension and 8 of 63 (13%) under ADR-62's
  operator, from two defs, all on sites master does not protect. Literal arguments into summarised
  parameters are rare: 69 across eight trees.
- The exact-class restriction does not close the shapes the summary assumes away. In the reviewer's fixtures,
  each with an exact-class argument, the probe fired where Ruby raises something else first (a user
  `check!(x)` that raises `ArgumentError`; `Kernel.raise`) and where the call succeeds (a helper that does
  `o.extend(Shout)` on the parameter before `x.shout`, a false positive on correct code). The inline rule has
  the second exposure too (`o = Object.new; decorate!(o); o.shout` reports `call.undefined-method`), but there
  the caller can see the helper; across a call boundary it cannot.
- The value, if any, is edit-time and agent-loop feedback (a just-typed `up(1)`), which a corpus of committed
  code cannot measure.

## Decision fed to ADR-67

- The nominal guess from the in-body method set: not pursued in any of the three uses. This narrows the
  2026-07-06 spike, which called carrier-free nominal resolution FP-safe (zero or several matches give
  `untyped`) but low-yield: with an index that misses definers, a single match is not safe either. WD2's own
  re-evaluation trigger (a codebase without the AR-attribute trap) still stands for the structural bound.
- The must-raise call-site check: deferred. Re-enter with the exact-class restriction; a summary that also
  ends at the parameter escaping into an earlier call and at a non-local exit through a user or qualified
  call; a run over test roots, where deliberate wrong-type calls (`expect { up(1) }.to raise_error`) live; an
  ADR-67 amendment that separates "a parameter's inferred type" from "a call that must raise
  `NoMethodError`"; and evidence from the edit-time surface (the language server, or an agent loop's mutation
  oracle) that the measured kills turn into caught edits.
