# Only a concern's own blocks place a `def`, and a constant write passes the concern-shape test only with an inert value

- **PR:** [#3647](https://github.com/rigortype/rigor/pull/3647)
- **Issue:** [#3562](https://github.com/rigortype/rigor/issues/3562)
- **Class:** open-choice
- **Precedent:** [ADR-119](../docs/adr/119-discovery-fact-certainty.md)
- **Decided:** 2026-12-04

## Background

ADR-119's amendment (A6) defines `closed?` as `known`, no taint, and no block or unattributed `def` of the name.
The design record reads "unattributed" as "an ownerless range row no handle names": a `def` written in a block
is attributed to the class around it whenever a def handle of the file names it. That reading is what lets
`closed?` stop counting the `included do` and `class_methods do` blocks of an unrelated concern, which the name
test of slice S0 counted (75 of mastodon's 76 named ownerless rows).

A handle attributes a `def` in *any* block of a class body to that class, though. In

```ruby
class K
  def self.patch(&body) = Other.class_eval(&body)
  patch do
    def greet = :patched
  end
end
```

the handle files `greet` under `K`, Ruby defines it on `Other`, and `method_definers("Other", :greet)` would be
`Known`, untainted and, under the design's reading, closed with `Base#greet` as its single answer. The amendment
does not say which blocks a handle may be trusted for.

A7's concern-shape test has the same kind of gap: it admits "constant writes" as direct statements, and
`X = define_method(:greet) { }` or `X = (def greet; end)` is a constant write.

## Options and trade-offs

- **The design's reading.** Every block `def` a handle names is attributed. Closes the most sets, and answers
  `closed?` true on the program above. A wrong `closed?` is what makes a rename unsafe.
- **Keep S0's name test.** Any block `def` of the name anywhere withholds `closed?`. Never wrong this way, and
  narrows nothing: S2 would add no closed set.
- **Trust the handle only for a concern's own blocks.** A `def` is placed when it is a direct statement of a
  receiverless, argument-less `included`, `prepended` or `class_methods` block that is a direct statement of a
  `module` body holding `extend ActiveSupport::Concern`, and a handle names it. It then withholds `closed?` only
  for a class whose instance or singleton chain holds the module. Every other block `def` is unattributed: it
  withholds `closed?` for every read of the name, and a reader that lists adds its site to every answer of the
  name. This keeps the Rails narrowing and refuses the program above.

For the shape test: admit any constant write (the design's text), or admit one only when its value holds no
`self`, no receiverless call, no `def` / `class` / `module` / `class <<`, no `super` or `yield`, and no constant
spelled as the module's own name. The stricter rule refuses a concern whose constant is built by a receiverless
helper call (`LIMIT = default_limit`), which then answers `external_unknown` as it does today.

## Decision

The third option, and the stricter constant rule. Both only withhold: `closed?` is true in fewer programs than
the design's reading allows and in no program where the name test of S0 was false and the design would be too,
and the shape test passes fewer modules. The project rule is that a wrong answer on correct code costs more than
a withheld one, and `closed?` is read by features that edit. The cost is on list answers: a `def` in a Thor
`no_commands do` block, or in any other DSL block, joins every answer for its name, where the design would have
listed it under the class around it only. The four mastodon-shaped concerns of the design record still pass the
shape test, and the witness fixtures state the same verdicts with and without the site reader.

ADR-119 is the precedent for the criterion (a reader that edits needs more than `Known`); the amendment's text is
not changed, and `docs/internal-spec/reflection.md` binds the narrower rule.

## To undo

In `lib/rigor/reflection/definition_sites/file_read.rb`, make `concern_block_def?` true for every `def` and drop
the `inert?` test from `inert_constant_write?`; update the `DefinitionSites` entry of
`docs/internal-spec/reflection.md` and the "leaves a `def` unattributed in every block…" and "fails closed on
any other direct statement" examples of `spec/rigor/reflection/definition_sites_spec.rb`. The definition provider
(#3563) and the references ledger (#3567) will read both rules once they land.
