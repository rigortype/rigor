# rigor-rspec

Validates RSpec `let` / `subject` declarations per `describe` / `context` scope
and narrows locals through `expect(x).to` matchers, with no RSpec runtime
dependency.

Activate it under `plugins:` (bundled in `rigortype`):

```yaml
plugins:
  - rigor-rspec
```

## What it checks

```ruby
RSpec.describe "User" do
  let(:user) { :alice }
  let(:user) { :bob }            # ← warning: duplicate `let(:user)`

  let(:tags) { tags.map(&:up) }  # ← error: self-referencing let

  context "when admin" do
    let(:user) { :admin }        # ← OK: different scope
  end
end
```

Output from `plugins/rigor-rspec/demo/`:

```text
spec/errors_spec.rb:23:3: warning: duplicate `let(:user)` in this scope (first declared at line 22); the last declaration wins at runtime [plugin.rspec.duplicate-let]
spec/errors_spec.rb:27:3: error: `let(:tags)` references its own name `tags` — this will infinite-loop at runtime [plugin.rspec.self-reference]
```

Recognises `RSpec.describe … do`, nested `describe`/`context … do`,
`let(:name)`/`let!(:name)`, and `subject(:name)`/bare `subject`.

## Matcher narrowing

`expect(x).to MATCHER` narrows a plain local `x` for the rest of the example
body:

```ruby
RSpec.describe "Counter" do
  it "narrows through the matcher" do
    count = rand(10) if rand(2).zero?  # count is Integer?
    expect(count).to eq(42)            # count is 42 from here on
    count + 1                          # no possible-nil-receiver warning
  end
end
```

| Matcher | Effect on `x` |
| --- | --- |
| `eq(literal)` / `eql(literal)` | meet with `Constant<literal>` (see below) |
| `be_a(T)` / `be_kind_of(T)` / `be_instance_of(T)` / `be_an_instance_of(T)` | meet with `T` |
| `be_nil` | narrow to `Constant<nil>` |
| `match(/regex/)` | keep `String`/`Symbol`, read `Object`/`BasicObject`/module as `String \| Symbol`, drop `nil`/`true`/`false`/numerics (unless `match`/`to_str`/`==` defined on them); unchanged if anything else may be present |
| `not_to be_nil` / `to_not be_nil` | narrow away from `nil` |
| `not_to be_a(T)` / `be_kind_of(T)` / `be_instance_of(T)` / `be_an_instance_of(T)` | narrow away from `T` |
| `not_to eq(literal)` / `eql(literal)` / `match(/regex/)` (and `to_not`) | unchanged |

`be_truthy`, block expectations (`expect { ... }.to ...`), and non-local
arguments (`expect(foo.bar)`) do not narrow.

### Equality is a meet, not a replacement

Because `x == literal` dispatches on `x`, `eq` and `eql` narrow each union
member individually across the nine `EQUALITY_CORE_CLASSES` (`Integer`, `Float`,
`Rational`, `Complex`, `String`, `Symbol`, `NilClass`, `TrueClass`, `FalseClass`):

- A member of the literal's class (or a refinement like `decimal-int-string?`)
  narrows to the literal (`Integer?` + `eq(9)` → `9`; `Float` + `eq(0.0)` keeps
  `Float` since `-0.0 == 0.0`).
- Under `eq`, other numeric members stay (`Integer | Float` + `eq(1)` →
  `1 | Float`); under `eql`, they are dropped (`1`). Non-matching core classes
  are dropped.

The local keeps its full type unchanged when:

- any member is `Dynamic` or outside `EQUALITY_CORE_CLASSES` (user classes,
  `Numeric`, `Array`, `Hash`), including when the literal is `nil`/`true`/Symbol;
- the project defines `==` (for `eq`) or `eql?` (for `eql`) on the literal's
  class, or on a reopened core ancestor of a member (`Numeric`, `Object` — which
  keeps that member unnarrowed while others narrow);
- the local is unbound, no scope exists, or no member survives (`nil` + `eq(9)`).

## Configuration

No configuration knobs. Walks `paths:` and skips files without `RSpec.describe`.

## Limitations

- **No `let`-typo detection** inside `it` bodies, **no mock-target validation**
  (`receive(:nme)`), and **no shared-context resolution** (`include_context`,
  `it_behaves_like`).
- **Intra-block self-reference only** (indirect cycles via helpers are not
  flagged).
- Constant validation (`RSpec.describe SomeClass`) belongs to the core engine.
- **No roots for [`rigor unused`](../02-cli-reference.md#rigor-unused):** spec
  references must stay tagged as test code so **Reachable only from test code**
  stays accurate.

## Related plugins

`rigor-rspec-rails` and `rigor-shoulda-matchers` handle behavioral Rails/Shoulda
matchers separately.

## Plugin internals

See the [plugin's README](../../../plugins/rigor-rspec/README.md),
[`examples/`](../../../examples/README.md), and
[`rigor-plugin-author`](../08-skills.md).
