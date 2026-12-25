# A class-object argument refused only in part is reported on a direct flow alone

- **PR:** [#4330](https://github.com/rigortype/rigor/pull/4330)
- **Issue:** [#4239](https://github.com/rigortype/rigor/issues/4239)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-25

## Background

`call.argument-type-mismatch` reported a class-object value that correct code had already tested. With `Q#one:
(singleton(Integer)) -> void` and `c = flag ? Integer : String`, each of `Q.new.one(c) unless c == String`, `... if
[Integer, Float].include?(c)`, `... if c.name == "Integer"` and `ok = c == Integer; Q.new.one(c) if ok` was reported,
and Ruby passes only `Integer` in every one. A class-object type is an upper bound (`singleton(Numeric)` holds
`Integer`), so the falsey edge of `==` cannot drop a member, and membership, reflection and a stored guard are not
narrowing at all. Issue #4239 asked for narrowing; two design consults agreed that narrowing can settle only the truthy
comparisons, and the coordinator's comment on the issue settled the rest as this rule. Nobody had decided before that a
call-site report may be withheld because of how the file reads a local.

## Options and trade-offs

- **Narrow every spelling.** It needs an exact class-object type the model does not have (an ADR-3 change), and still
  leaves reflection and stored guards.
- **Report only an argument written at the call or in the statement before it.** The stricter rule of the second
  consult. It loses more real reports and treats class objects unlike instance unions, which report under a correlated
  condition today.
- **Withhold on a value the flow has read (taken).** It removes reports and adds none. Its cost is a real mistake that
  goes quiet: once a class-object local has any other read, a wrong class in it is no longer reported (`c = flag ?
  Integer : String; puts c; Q.new.one(c)`).
- **Leave it.** The reports stay on correct code, and #2851's union rule cannot land over them.

## Decision

A `call.argument-type-mismatch` whose refused argument is made only of class objects, and whose refusal is partial, is
reported only on a direct flow.

- *Partial*: some member is not provably disjoint from some `singleton(P)` the parameter names, across every overload.
  Provably disjoint is `MemberConsistency::RbsProof`'s answer (both are core or stdlib classes with an RBS chain that
  agrees with Ruby's, and neither chain holds the other), and never for two `Errno::` names. A total refusal, a
  parameter that names no `singleton`, and an argument with a member that is not a class object report as before.
- *Direct flow*: the argument is not a variable read; or it reads a local that, in the innermost enclosing `def`,
  `class` / `module` / `class << x` body or program, has that argument as its only read and at most one write, a `c =
  value` statement whose value is neither a variable read nor another write. An instance, class or global variable, a
  multiple-assignment or other target, an operator write, and a `binding`, `eval` or `instance_eval` call in the body
  withhold.

Readings made while building it, each toward withholding except the last:

- "Statement-level" is a statement another statement follows, so `x = begin; c = v; end` and `x = (c = v)` are not plain
  writes.
- Locals are counted by name within a body, so a block parameter that shadows a local, and the same parameter name in
  two blocks, count together.
- Parentheses around the argument or the written value are read through.
- `it` and a numbered parameter are locals.
- The three opaque calls are matched by name with any receiver, the block form of `instance_eval` included.
- A parameter is not a write, an optional one included.

Measured: `tool/engine_diag_diff.rb` removed no row and added none on Rigor's own `lib` (1 row on each side) and on a
copy of faraday's `lib` (3 rows on each side), so neither corpus holds a report the rule withholds, lost or false. The
spec's programs are what show both: 17 reports that go, and the report on `puts c; Q.new.one(c)` that goes with them.

## To undo

Delete the `class_object_flow_unread?` line in `lib/rigor/analysis/check_rules/argument_type.rb`; `ClassObjectFlow`, its
reader on `LexicalMethodSites`, the mark and the paragraph in `docs/type-specification/diagnostic-policy.md` then go
with it. The second consult's stricter rule would replace `ClassObjectFlow#direct?` alone. #4238 (the union rule of
#2851) is planned on top of this rule and would report on the flows it now withholds if it were removed.
