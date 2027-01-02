# The methods that ask `self` what it is take a row in the object-effects ratchet

- **PR:** [#4507](https://github.com/rigortype/rigor/pull/4507)
- **Issue:** [#4501](https://github.com/rigortype/rigor/issues/4501)
- **Class:** gate-row
- **Precedent:** [#4214](https://github.com/rigortype/rigor/pull/4214)
- **Decided:** 2027-01-02

## Background

`spec/rigor/effects/object_effects_ratchet_spec.rb` fails when `lib/` spells a new list of selectors that the object-effects table also has rows for. `OperandIvarRewrites::IDENTITY_NAMES` lists the `Kernel` methods that only ask `self` what it is (`class`, `nil?`, `frozen?`, `is_a?` and others). A call to one of them in another call's operands writes no instance variable, so `$stdout.puts(self.class.name)` must not forget what the program knows about them.

## Options and trade-offs

- **Pin the list with the reason `PREDICATE`.** The ratchet already gives that reason to `SelfCallIvarWrites::SELF_SAFE_NAMES`, which holds the same names for the same question. The total of lists still to move into the table does not change.
- **Read the names from the table.** Its rows say what a call does to its receiver's contents. A method that reads its receiver may still run the program's own code (`inspect`, `==`), and `__method__` and `block_given?` are not in it, so the projection would answer another question.
- **Drop the list.** `self.class.class_eval { … }` then widens every instance variable in a class whose ancestors the write proof cannot read, and an existing spec fails.

## Decision

The first. The row is `"rigor/inference/operand_ivar_rewrites.rb#IDENTITY_NAMES" => [1, PREDICATE]`, for the same reason #4214 recorded its predicate list.

## To undo

Remove the row together with `IDENTITY_NAMES` and `identity_call?` in `lib/rigor/inference/operand_ivar_rewrites.rb`.
