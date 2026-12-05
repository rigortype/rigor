# The typed lane refuses a receiver whose value may come from where the typer reads only the static class

- **PR:** [#3701](https://github.com/rigortype/rigor/pull/3701)
- **Issue:** [#3564](https://github.com/rigortype/rigor/issues/3564)
- **Class:** open-choice
- **Precedent:** [#3662](https://github.com/rigortype/rigor/pull/3662)
- **Decided:** 2026-12-05

## Background

The typer types a method call's value from the static class's `def`, a block parameter from the signature of the method that yields, and an instance variable from the writes it sees. Where a subclass overrides the method or writes the variable, Ruby's receiver is another class (#3697's review, shape f2: `Factory#show = make.label` run on a `SubFactory` whose `make` builds an `Other`). The earlier round refused a call in the receiver's chain only where a project subclass or includer overrode it. #3701's review found wrong single locations through every other spelling: `(make).label`, `x = (make); x.label`, a ternary, a rescue modifier, `begin`, `@cache ||= make`, a helper `def item = make`, `@it = make` in `initialize`, `Foo.new` where `Foo` or an extended module defines `new`, a global, `send(:extend, M)`, `M.send(:extend_object, x)`, and an ivar extended through `send` in another method.

This is the coordinator's decision on #3701's first fix round (2026-12-05), which asked for conservative cuts over clever rules. This entry records it for the maintainer's ratification.

## Options and trade-offs

- **Follow overrides through each spelling.** Each shape the review found has a sibling it does not name.
- **Refuse every value whose source the typer reads from the static class** (`DefinitionProvider::ReceiverSource`): a method call but `Foo.new` on a constant whose class object has no project `new` (its own, a superclass's, an extended module's); a block or lambda parameter; a multiple-assignment, `for`, `rescue =>` or pattern target; an operator write; a global or class variable; a constant that holds no class; an instance variable any project method writes from a non-literal, a literal `instance_variable_set` names, a holder class writes itself, a class-level one, or one a project file names as the receiver or argument of a widening call; a local its scope reads reflectively or widens, a `send` naming a widening call or a name no literal spells included. It reads through parentheses, `begin` and its `rescue` and `else` bodies, a rescue modifier, `if`, `unless`, the ternary, `&&`, `||` and a local's writes. A `class << self` body reads `self` as unknown, since `self` there is the singleton class.

## Decision

The second. Chained calls (`a.b.c`) and receivers held in instance variables mostly refuse now; the F-11 tables in #3701's body give the counts on Redmine and Liquid.

## To undo

`DefinitionProvider::ReceiverSource` (the trace and the two text tests), `TypedLane::Reading#receiver_members`, `#exact?` and `#self_known?`, and `Reflection::DefinitionAnswer::Overrides.ivar_written_below?`. Pinned by the typed lane's spec (§ "a refusal"), `receiver_source_spec.rb`, and the `f2_*`, `new_*`, `send_extend_*`, `extend_object_local`, `global_receiver` and `singleton_class_body` witness fixtures.
