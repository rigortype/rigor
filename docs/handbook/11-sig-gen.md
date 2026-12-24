# Generating RBS with rigor sig-gen

When `rigor check` is happy with your code but `sig/` is still mostly empty, `rigor sig-gen` emits Rigor's inferred signatures as RBS so Steep, IDE tooltips, and downstream consumers see what Rigor sees.

## When to reach for it

- You inherited a Ruby project with zero RBS coverage and want a starting point more accurate than `rbs prototype rb`.
- You added a method and want the corresponding `.rbs` file updated without retyping the signature by hand.
- Existing RBS declares `() -> Numeric` when Rigor proves `() -> Integer`, and you want to review and apply the tighter return.

`sig-gen` does **not** replace hand-authored RBS that captures intent the source does not — for example, a `_ToStr` parameter contract when current callers only happen to pass `String` (see [`--params`](#the---params-policy)).

## A first run

Given `lib/calc.rb`:

```ruby
class Calc
  def add(a, b)
    "sum"
  end

  def greet(name)
    "hi"
  end
end
```

and an empty `sig/`, `rigor sig-gen` prints RBS proposals without touching disk:

```text
$ rigor sig-gen
# lib/calc.rb
class Calc
  # [new]
  def add: (untyped, untyped) -> String
  # [new]
  def greet: (untyped) -> String
end
```

## Output modes

| Mode | Behaviour |
| --- | --- |
| `--print` (default) | Print proposed RBS to stdout, grouped by source file and class. |
| `--diff` | Show a unified-style diff comparing existing declarations against inferred spellings. Read-only. |
| `--write` | Apply proposals inside `signature_paths` (default `sig/`). Creates files, inserts new methods, and appends new class blocks. |
| `--check` | Dry-run `--write` and exit `1` if anything would change or be refused. |

The four flags are mutually exclusive. `--write` only modifies files under `signature_paths`; anything outside is reported as `skipped_outside_sig_root`.

### Keeping `sig/` current in CI

`--check` is the freshness gate:

```sh
rigor sig-gen --check lib
```

It exits `0` (`sig/ is up to date`) when nothing would change, and exits `1` when `--write` would create/update a file or refuses a method (`sig.skipped.inline-differs`). Because `--write` declines `tighter-return` updates unless `--overwrite` is set, `--check` only flags them when `--check --overwrite` is passed. Always pass `--check` the same `--params` and `--effect-envelopes` flags your `--write` uses.

## Classification model

Every method `rigor sig-gen` considers lands in one of six states:

| Classification | Meaning |
| --- | --- |
| `new-file` | No RBS file declares the receiver class. |
| `new-method` | An RBS file declares the class, but not this method. |
| `tighter-return` | Existing RBS declares the method, and the inferred return is a strict subtype of the declared return. |
| `inline-overwrite` | Under `--overwrite`: an inline `# @rbs` / `#:` method whose `sig/` declaration disagrees is replaced by the inline one. |
| `equivalent` | Nothing to propose (identical/wider/unrelated return, `void` return, overloaded declaration, `alias`, or an already-declared `initialize`). |
| `skipped` | Disqualified for one of the `sig.skipped.*` reasons below. |

Common `sig.skipped.*` reasons (listed per reason in stderr summary, or per row under `--format=json`):

- `sig.skipped.untyped-return` — body types as `Dynamic[top]`; emitting `untyped` would be noise.
- `sig.skipped.user-authored` — `--overwrite` was not set and an existing declaration would be replaced.
- `sig.skipped.inline-declared` — `.rigor.yml` sets `sig_gen.inline_declared: skip` and the method is declared inline.
- `sig.skipped.inline-generic-class` / `sig.skipped.generic-reopening` — the class is generic inline (or has bounded/defaulted type parameters in loaded RBS) and `sig/` does not declare the matching header yet.
- `sig.skipped.inline-not-read` / `sig.skipped.inline-import-unresolved` — the inline reader dropped an annotation or could not resolve a `# @rbs use` import.
- `sig.skipped.inline-differs` — inline and `sig/` declarations disagree (`--write` and `--check` exit `1`).
- `sig.skipped.overridden-bot` / `sig.skipped.abstract-method` / `sig.skipped.template-method` — body types as `bot` (never returns), but the method is overridden, raises `NotImplementedError` / `Abstract…`, or dispatches to an overridden/abstract method.
- `sig.skipped.top-level-def` — plain top-level `def` (private `Object` method); listed in JSON but never written to `sig/`.
- `sig.skipped.uncertain-module-function` — conditional visibility between `module_function` and the `def`.
- `sig.skipped.platform-guarded` — defined under a `RUBY_ENGINE` / `RUBY_PLATFORM` / `defined?` guard with another definition or a `bot` stub.
- `sig.skipped.non-utf8-name` — the declaration would hold a name that is not UTF-8 text (from a source file with another `coding:`), such as the method, a parameter, or the class or superclass around it. An `.rbs` file cannot hold it.
- `sig.skipped.unrenderable-rbs` — Rigor rendered invalid RBS and dropped the line rather than writing a broken `.rbs` file (please report this as a Rigor bug).

### Tighter returns keep declared parameters

A `tighter-return` replaces only the return type, preserving visibility, annotations, type parameters, parameter list, and block:

```text
$ rigor sig-gen --diff lib/c.rb
--- lib/c.rb: C#m
- def m: (Integer x) -> untyped
+ def m: (Integer x) -> Float
```

Methods declared only on an ancestor receive a new override in the child's own class with `untyped` parameters. Overloaded declarations (`def m: (A) -> B | (C) -> D`), local `alias` declarations, and already-declared `initialize` methods (except under `--params=observed` when `untyped` slots can be filled) are left alone.

When an existing signature declares `-> untyped`, literal returns are widened to their class (`1` → `Integer`, `true`/`false` → `bool`, `[1, "a"]` → `[Integer, String]`) while `nil`-only bodies stay `untyped` to avoid breaking subclasses. Similarly, `-> void` and wider declared returns (such as `-> String` over `"bot"`) are never narrowed by `sig-gen`.

## Methods declared inline

When a method carries `# @rbs` or `#:` annotations, `sig-gen` copies your authored contract into `sig/` rather than inferring over it:

```ruby
class Greeter
  # @rbs name: String
  # @rbs return: String
  def greet(name) = "Hello, #{name}"

  #: () -> Integer
  def count = 1

  # @rbs num: Float
  def pair(num) = [num, num.to_s]
end
```

```text
$ rigor sig-gen
# lib/greeter.rb
class Greeter
  # [new]
  def greet: (String name) -> String
  # [new]
  def count: () -> Integer
  # [new]
  def pair: (Float num) -> [Float, String]
end
```

`count` stays `Integer` (authored intent), while `pair` keeps its authored `Float` parameter and infers `[Float, String]` from the body. `initialize` is always written `-> void`.

When both inline and `sig/` declarations exist and agree as types, `sig-gen` is silent. When they disagree, `sig-gen` refuses the method (`sig.skipped.inline-differs`) and exits `1`:

- To keep the inline declaration, re-run with `--write --overwrite` (replacing the `sig/` member wholesale).
- To keep `sig/`, update or remove the inline comment.

If you run Steep with `inline: true` alongside `signature "sig"`, avoid duplicate definitions by skipping inline-declared methods:

```yaml
sig_gen:
  inline_declared: skip
```

## The `--params` policy

`--params=POLICY` controls how parameter types are emitted:

| Policy | Behaviour |
| --- | --- |
| `untyped` (default) | Emits `untyped` for every parameter, keeping parameter contracts lenient and under your control. |
| `observed` | Collects argument types from call sites under `--observe=PATH...` (defaults to `test_paths:`, or `spec/` / `test/`), widens literals to their classes, and emits the union. |
| `observed-strict` | Reserved for future capability-role widening (`_ToStr`, `_ToS`, …). Currently a usage error. |

Rigor defaults to `untyped` so existing test calls do not accidentally freeze a narrower parameter contract than the method body actually supports. Opt into `--params=observed` when you want caller-observed unions written into `sig/`.

### RSpec and Minitest observations

Under `--params=observed`, `sig-gen` recognises common RSpec bindings (`RSpec.describe Foo`, `describe Foo`, `subject`, `let` / `let!`, `before { @ivar = ... }`, `described_class.new`) even without `rigor-rspec` installed:

```ruby
RSpec.describe Calc do
  subject { Calc.new }         # binds :subject → Calc
  let(:other) { Calc.new }     # binds :other   → Calc
  before { @calc = Calc.new }  # binds @calc    → Calc

  it "..." do
    subject.greet("Alice")     # observed: Calc#greet receives String
    other.greet("Bob")         # observed: same
    @calc.greet("Carol")       # observed: same
    described_class.new.add(1, 2)  # observed: Calc#add receives Integer, Integer
  end
end
```

In Minitest suites under `test/`, receivers assigned in `setup` read as `Foo | nil`; calls to methods that `nil` does not respond to are still observed as `Foo`.

## Emitting effect annotations

When `.rigor.yml` has an `effects:` block, `sig-gen` emits `%a{pure}` above methods proven to have no observable side effects:

```ruby
class Label
  def render
    parts = []
    parts << "a"
    parts.join
  end
end
```

```text
$ rigor sig-gen
# lib/label.rb
class Label
  # [new]
  %a{pure}
  def render: () -> String
end
```

Pass `--effect-envelopes` to also emit labelled envelopes such as `%a{rigor:v1:effect io.db, nondeterministic.time}` for methods with effects.

To avoid emitting false contracts, `sig-gen` withholds effect annotations when:

- Any reachable call could not be resolved (`sig.effect.withheld-non-exhaustive`).
- The method is only clean because `effects.tolerated:` hid an effect (`sig.effect.withheld-tolerated`).
- A callee has no effect description (`sig.effect.withheld-unclaimed-callee`).
- The method or class already carries an authored envelope (`sig.effect.withheld-declared`).
- The target declaration already carries annotations under `--write` (`sig.effect.left-unreadable`).

## Type aliases and method shapes

**Project type aliases:** When a generated type matches the exact member set of a non-generic union `type` alias declared in your own `sig/` within the enclosing namespace, `sig-gen` folds it to the absolute alias name (e.g. `::MyApp::status`) rather than printing a long union. Core, stdlib, gem, and plugin aliases are never substituted.

**Supported shapes:**

- Instance methods (`def foo`) with any parameter shape (optional, rest, keyword, `...`, `&block`, rendered as `?{ (*untyped) -> untyped }`).
- Singleton methods (`def self.foo` and `class << self`).
- `attr_reader`, `attr_writer`, and `attr_accessor` with literal symbol arguments (emitted as `def name: () -> T`; existing short-form `attr_*` declarations are treated as user-authored).
- Empty subclasses of core/stdlib classes (`class MyHash < ::Hash[untyped, untyped]`) and `::`-anchored names when shadowed by an enclosing module.

**Not covered yet:** `define_method(:name) { ... }`, `Data.define`-generated readers without a `def`, and methods whose body types as `Dynamic[top]`.

## Safety and reviewing `--diff`

`--write` creates new `.rbs` files under your first `signature_paths` entry, inserts new methods before the closing `end` of existing classes (preserving untouched lines verbatim), and never modifies `attr_*` declarations or existing methods without `--overwrite`.

Always review `--diff` before running `--write --overwrite`. If a `tighter-return` drops union members that the existing RBS declares (such as `T | nil → T` or `false | true → true`), treat it as a sign of incomplete inference on an early-return or branch path and keep the existing signature.
