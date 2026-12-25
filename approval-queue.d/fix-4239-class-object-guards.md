# A guard that compares a class object with a class constant narrows by reading `singleton(C)` as an upper bound

- **PR:** [#4342](https://github.com/rigortype/rigor/pull/4342)
- **Issue:** [#4239](https://github.com/rigortype/rigor/issues/4239)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-25

## Background

`c == Integer`, `c.equal?(Integer)` and `c <= Integer` did not narrow a local typed `singleton(Integer) | singleton(String)`, so the call the guard makes safe was reported. The issue asked for the truthy edge to keep the member for the class and the falsey edge to remove it. Two design consults, neither shown the other's answer, both found that wrong for an upper bound and differed on the points below; the coordinator settled them in the issue's last design comment, and this change builds that.

## Options and trade-offs

- **What `singleton(C)` holds.** An exactness bit on the type would let the falsey `==` drop the member, at the cost of a second kind of class-object type through every consumer. Without one, `singleton(C)` is `C` or any class below it, and the only exact class object is the constant operand, known from syntax.
- **The falsey edge of `c == K` for the member that is `K`.** Dropping it is what the issue asked, and is wrong: `Class.new(Hash).new.class == Hash` is false. A `Dynamic[singleton(K)]` residue would silence the call behind `unless c == String`, and would make everything after a join untyped. Keeping the member builds no `Dynamic`; that call stays reported by this change and is left to the argument rule (the second pull request for the issue).
- **How "unrelated" is known.** `Environment#class_ordering` answers `:disjoint` for `Random` against `Random::Base` and for two `Errno` names that are one class. A wrong "disjoint" becomes a wrong `bot`, which reads as an exhausted `if` / `elsif` chain. One grade was taken: "below" and "above" from RBS (outside the ancestry Ruby contradicts) joined with the project's declared ancestry, "disjoint" only by `RbsProof`, everything else unknown. The cost is that a project or gem class is never proven apart from anything, so a guard against one keeps more members than it could.
- **Names that are one class.** `RbsProof` withholds any two names under `Errno::` and a list of aliases (`Net::HTTPServerException` / `Net::HTTPClientException`, the `OpenSSL::PKey` error classes, `JSON::State` / `JSON::Ext::Generator::State`). This also changes `rbs.contradicting-signature`: a signature and an inline annotation that name two such classes were a contradiction and are now undecided. A per-platform table of which `Errno` names share a number was the precise alternative; it differs between Linux and macOS.
- **Which values and slots.** Locals only, as literal equality narrowing is; every member a class object, with `nil`, `true` and `false` allowed beside them for `==`, `!=`, `equal?` and `eql?`. Any other member, an untyped one included, leaves the guard alone.
- **A redefined operator.** A class whose singleton side defines the operator in source, RBS or an extended module, or that extends `Comparable`, is left alone. A subclass no source shows may still redefine it; that is accepted.
- **`>=` and `>`.** In the table: they drop a member only on a proven edge.
- **What a `bot` edge records.** The class guards record the guard's class, read as "the passing value is an instance of it". The value that passes a class-object guard is a class object, so the edge records `Module`.

## Decision

The settled design as the issue's last design comment records it, with the edge table in `docs/type-specification/control-flow-analysis.md` § "Class-object guards" and the relation's contract in `docs/internal-spec/inference-engine.md`. Each choice takes the reading that reports nothing on correct code and builds no untyped value. No earlier decision covers how a class-object type is read on a failed identity test.

## To undo

Revert the PR: the guards stop narrowing, `ClauseCoverage` gets its own ancestry join back, and `RbsProof` reads the aliased names as unrelated again. The class-object argument report's follow-up for #4239 and the rebased #4238 are planned to read `ClassRelation`'s proven "disjoint", and would then need their own.
