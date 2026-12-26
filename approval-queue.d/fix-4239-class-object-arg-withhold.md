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

A `call.argument-type-mismatch` whose refused argument is made of class objects, alone or beside `Dynamic` members, and
whose refusal is partial, is reported only on a direct flow. No rule earlier in the class-object narrowing work is
needed: the rule carries its own proof of which classes are apart.

- *Partial*: the parameter names a `singleton(P)`, across every overload, and a member may still be a class it takes: a
  `Dynamic` member, or a class object not provably disjoint from some such `singleton(P)`. Provably disjoint means that
  both names, RBS class aliases read as their targets, are core or stdlib classes with an RBS chain that agrees with
  Ruby's (`MemberConsistency::RbsProof`), neither chain holds the other, and no name on one chain may be one object with
  another name on the other (`Errno::`, the two `Net` HTTP exception names, the `OpenSSL::PKey` error names, the two
  `JSON` generator state names). The list is the rule's own rather than `RbsProof`'s, so
  `rbs.contradicting-signature` does not change. A total refusal, a parameter that names no `singleton`, and an argument
  with a member that is neither a class object nor `Dynamic` report as before.
- *Direct flow*: the argument reads a local that, in the innermost enclosing `def`, `class` / `module` / `class << x`
  body or program, has that argument as its only read and at most one write, a `c = value` statement with no variable
  read or write in a result position of `value`; or it is not a variable read and has none in a result position. Result
  positions are found through parentheses, a ternary, `if` / `unless`, `case`, `&&`, `||` and `begin` / `rescue`, and
  not into a call. An instance, class or global variable, a multiple-assignment or other target, an operator write, and
  a bare `super` or a `binding`, `eval`, `instance_eval`, `class_eval` or `module_eval` call in the body withhold.
- *The rest of the call*: a withheld argument drops the report for the whole call, as the other declines do. Judging the
  next argument was tried and reported on programs Ruby runs, since the condition that makes the class object safe
  usually makes the value passed with it safe too (`Q.new.pair2(c, v) if c == Integer`).

Readings made while building it, each toward withholding except the last:

- "Statement-level" is a statement another statement follows, so `x = begin; c = v; end` and `x = (c = v)` are not plain
  writes.
- Locals are counted by name within a body, so a block parameter that shadows a local, and the same parameter name in
  two blocks, count together.
- Parentheses around the argument are read through.
- `it` and a numbered parameter are locals.
- The opaque calls are matched by name with any receiver, their block forms included.
- A parameter is not a write, an optional one included.

What goes quiet: a wrong class in a local with another read (`puts c; Q.new.one(c)`), and in a class, instance or global
variable, which the census does not follow, so `@c = flag ? Integer : String` passed to `singleton(Integer)` is never
reported. The same holds for a single wrong class that the proof never holds apart from the parameter's: two `Errno::`
classes, or a pair naming `KeyError`, `NameError` or `LoadError`.

Known limits:

- A call under a wrong guard (`Q.new.one(c) if c == String`), which raises in Ruby, is not reported: the guard reads
  the local. Narrowing class objects is [#4360](https://github.com/rigortype/rigor/issues/4360).
- A definite mismatch after a withheld argument goes unreported: with `pair2: (singleton(Integer), Integer) -> void`,
  `puts c; Q.new.pair2(c, "x")` says nothing about the `"x"`.
- Two `Errno::` classes are never proven apart, since which names share an errno depends on the platform:
  `k = Errno::EPERM; puts k; Q.new.enoent(k)`, for `enoent: (singleton(Errno::ENOENT)) -> void`, is not reported.
- `KeyError`, `NameError` and `LoadError` are never proven apart from another class where the `did_you_mean`
  signatures are loaded: they prepend a module, so `RbsProof#class_ancestors` answers nothing. Changing it would add
  `rbs.contradicting-signature` rows, so it is left.
- A union with a `nil` or another plain value beside the class objects still reports.
- A `Binding` reached through `send(:binding)` or another computed call still reports.
- A condition correlated with the value that reads no class object, `retry` and `redo` included, still reports.
- A value tested through a reader, a method, a constant, an element, `tap` or a block form still reports
  ([#4358](https://github.com/rigortype/rigor/issues/4358)).

Measured on the first version of the rule: `tool/engine_diag_diff.rb` removed no row and added none on Rigor's own
`lib` (1 row on each side) and on a copy of faraday's `lib` (3 rows on each side), so neither corpus holds a report the
rule withholds, lost or false. It was not completed for the later changes. The spec's programs are what show the rule.

## To undo

- In `lib/rigor/analysis/check_rules/argument_type.rb`: remove the `class_object_flow_unread?` line of
  `argument_report_withheld?`, `class_object_flow_unread?`, `mark_partial_class_object` and `singleton_class_names`,
  restore the two mismatch hashes the mark wraps, and drop their `private_class_method` names, the `require_relative`
  and the header's mention.
- Delete `lib/rigor/analysis/check_rules/class_object_flow.rb`, and its `require_relative` and `class_object_flow`
  reader in `lexical_method_sites.rb`.
- Delete the `lib/rigor/analysis/check_rules/class_object_flow.rb` entry from
  `spec/rigor/declaration_facts/producers.yml`.
- Delete `spec/rigor/analysis/check_rules/class_object_flow_spec.rb`,
  `spec/rigor/analysis/check_rules/class_object_flow_names_spec.rb`, and the three examples of
  `spec/rigor/analysis/check_rules/argument_type_spec.rb` that name Issue #4239's mark or "no file to ask".
- Remove the paragraph on class objects from the `call.*` row of `docs/type-specification/diagnostic-policy.md`, and the
  changelog fragment if it is unreleased.

The second consult's stricter rule would replace `ClassObjectFlow#direct?` alone. #4238 (the union rule of #2851) is
planned on top of this rule and would report on the flows it now withholds if it were removed.
