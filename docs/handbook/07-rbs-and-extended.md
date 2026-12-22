# RBS and RBS::Extended

When Rigor's inference cannot prove a type, the next escape hatch is RBS — Ruby's signature language. When RBS cannot express the precise contract you want, `RBS::Extended` adds a small annotation surface on top.

## When you need RBS

You probably need an RBS file when:

- A method's return type depends on an external gem Rigor's bundled stdlib does not cover.
- You want `call.argument-type-mismatch` to fire on bad arguments (in-source `def` does not enforce parameter contracts; only RBS-declared methods do).
- You want `def.return-type-mismatch` to fire when a body's inferred return drifts from the declared return.
- Another RBS-aware tool (Steep, ruby-lsp) will read the same file.

You probably do **not** need RBS when a private project method is short and Rigor already infers the right return type, or when it wraps methods that already have signatures.

## A first sig

In a fresh project:

```text
my-app/
├── lib/
│   └── slug.rb
└── sig/
    └── slug.rbs       # ← your sig
```

```ruby
# lib/slug.rb
class Slug
  def normalise(id)
    id.downcase.gsub(/\s+/, "-")
  end
end
```

```rbs
# sig/slug.rbs
class Slug
  def normalise: (String) -> String
end
```

Drop the `.rbs` file in `sig/` and Rigor picks it up automatically (`signature_paths` defaults to auto-detecting `sig/`). Calling `Slug.new.normalise(42)` then fires `call.argument-type-mismatch`.

## When the RBS shape is too wide

`Slug#normalise` always returns a non-empty, lowercase string, but RBS only says `String`. Attach an `RBS::Extended` annotation to express the narrower contract:

```rbs
class Slug
  %a{rigor:v1:return: non-empty-lowercase-string}
  def normalise: (String) -> String
end
```

Now:

```ruby
s = Slug.new.normalise("Hello World")
# s: non-empty-lowercase-string
s.empty?            # Constant<false>  — proven
s.size              # positive-int     — proven
s == "hello-world"  # bool — equality narrowing applies
```

The `.rbs` file remains valid RBS — `%a{...}` is standard RBS annotation syntax, so Steep, TypeProf, and ruby-lsp treat it as a comment while Rigor reads it as a refinement.

## The directive grammar

Seven per-method directives divide by *when* their fact applies: `return:` and `param:` retype the signature itself, `predicate-if-true` / `predicate-if-false` narrow a variable across branch edges, and `assert` / `assert-if-true` / `assert-if-false` narrow a variable after the call returns. Each is a `%a{rigor:v1:…}` annotation above the `def`; they stack in any order.

See [manual — RBS::Extended annotations](../manual/16-rbs-extended-annotations.md#per-method-directives) for the full directive table and [`docs/type-specification/rbs-extended.md`](../type-specification/rbs-extended.md) for normative merging and conflict rules.

## Refinement names

The full catalogue is in [`docs/type-specification/imported-built-in-types.md`](../type-specification/imported-built-in-types.md). A short reference:

| Family | Names |
| --- | --- |
| Empty / non-empty | `non-empty-string`, `non-empty-array[T]`, `non-empty-hash[K, V]` |
| Integer ranges | `positive-int`, `non-negative-int`, `negative-int`, `non-positive-int`, `non-zero-int`, `Integer[min..max]` |
| Float ranges | `Float[0.0..1.0]`, `Float[0.0...1.0]`, `Float[0.0..]`, `non-nan-float`, `finite-float` |
| String predicates | `lowercase-string`, `uppercase-string`, `numeric-string`, `decimal-int-string`, `octal-int-string`, `hex-int-string`, `literal-string` |
| Paired complements | `non-lowercase-string`, `non-uppercase-string`, `non-numeric-string` |
| Composed | `non-empty-lowercase-string`, `non-empty-uppercase-string`, `non-empty-literal-string` |
| Shape projections | `pick_of[T, K]`, `omit_of[T, K]`, `partial_of[T]`, `required_of[T]`, `readonly_of[T]` — see [chapter 4 § "Deriving new shapes"](04-tuples-and-shapes.md#deriving-new-shapes--pick_of--omit_of--partial_of--required_of--readonly_of). |

## Declaring conformance — `conforms-to`

Attach `conforms-to` to a `class` or `module` declaration to assert that it satisfies a named structural interface:

```rbs
%a{rigor:v1:conforms-to _RewindableStream}
class MyBuffer
  def read: (Integer) -> String
  def rewind: () -> void
end
```

If `MyBuffer` is missing a required method, Rigor reports `rbs_extended.unsatisfied-conformance`. Because implicit structural checking only runs where a value is passed to an interface-typed parameter, `conforms-to` lets libraries assert structural contracts upfront without waiting for a caller. See [manual — `conforms-to`](../manual/16-rbs-extended-annotations.md#conforms-to--a-checked-structural-contract).

## Bounding what a method *does* — effect envelopes

You can also constrain a method's side effects:

```rbs
class UserRepository
  %a{rigor:v1:effect io.db}
  def find: (Integer) -> User

  %a{pure}
  def slug: (String) -> String
end
```

`%a{rigor:v1:effect io.db}` limits the method to database effects; `%a{pure}` (standard RBS/Steep syntax) declares no observable side effects. Both permit mutating locally allocated objects that never escape.

The payload is a comma-separated list of labels from [effect-labels.md](../type-specification/effect-labels.md). Placing the annotation on a `class` or `module` applies it to all its methods (including reopenings and `attr_writer`, but not subclasses); per-method annotations override it.

Envelopes cover the method's transitive call graph. If `find` reaches an HTTP call through a helper, Rigor reports the full call chain on the Ruby `def`:

```text
lib/user_repository.rb:12: warning: Method UserRepository#find
performs io.network.http (Net::HTTP.get via PaymentGateway#charge),
but is declared %a{rigor:v1:effect io.db} at sig/repo.rbs:3,
so io.network.http exceeds the envelope.
```

Rigor never reports suspected effects from unresolved calls ("and possibly more"). Effect checking is on by default; set `effects.check: false` to keep [`rigor effects`](../manual/02-cli-reference.md#rigor-effects) reporting without diagnostics, or `effects: false` to disable collection altogether.

Misspelling a known label leaves the tag unbounded (to avoid false positives) and reports [`effect.unknown-label`](../manual/04-diagnostics.md#rule-effect-unknown-label) with the nearest match; unrecognised words that resemble no known label stay silent so you can define your own roots.

## Worked examples

### Assertion gates and negations

```rbs
class Validator
  %a{rigor:v1:assert x is non-empty-string}
  def assert_non_empty: (String x) -> void
end
```

```ruby
def configure(host)
  Validator.new.assert_non_empty(host)
  # host: non-empty-string after this call
  host.size   # positive-int — proven
end
```

Payloads can be negated with `~T` (for example `%a{rigor:v1:assert x is ~nil}`), and can target the receiver via `self` (`%a{rigor:v1:assert self is Connected}`). If you know PHPDoc's `@phpstan-assert`, see the mapping in [appendix: Coming from PHPStan](appendix-phpstan.md#the-phpstan-assert-family).

### Type predicates

```rbs
class Range
  %a{rigor:v1:predicate-if-true value is Integer}
  def integer?: (untyped value) -> bool
end
```

```ruby
def double_if_int(value)
  if (1..10).integer?(value)
    # value: Integer  in the truthy branch
    value * 2
  else
    value
  end
end
```

### Parameter overrides

```rbs
class FileLoader
  %a{rigor:v1:param: path is non-empty-string}
  def load: (String path) -> String?
end
```

`param:` both checks call sites (`FileLoader.new.load("")` fires `call.argument-type-mismatch`, even if the runtime would return `nil` gracefully) and narrows the parameter inside the method body.

## Where annotations belong

Group `RBS::Extended` annotations above the `def` in `.rbs` files:

```rbs
class Slug
  %a{rigor:v1:return: non-empty-string}
  %a{rigor:v1:param: id is non-empty-string}
  def normalise: (String id) -> String
end
```

You can also write them **in a `.rb` file** inside an inline-RBS comment on the same line as the method type:

```rb
class Slug
  #: %a{rigor:v1:return: non-empty-string} (String id) -> String
  def normalise(id) = id.strip
end
```

`%a{}` is standard inline-RBS syntax, so the inline-RBS reader copies every `RBS::Extended` directive (including `%a{pure}` and `%a{rigor:v1:effect …}`) onto the generated signature just as if it lived in `sig/`. An own-line `# @rbs %a{…}` is `rbs-inline` gem syntax: the default built-in reader drops it with a notice, while `reader: rbs-inline` reads it (see below).

Rigor has no custom comment dialect beyond `# rigor:disable` / `# rigor:disable-file` for suppression.

## Inline RBS in Ruby source — the `rigor-rbs-inline` plugin

A bundled plugin lets you write method types directly above `def` in `.rb` files using the inline-RBS syntax of `rbs` and [rbs-inline](https://github.com/soutaro/rbs-inline):

```rb
class AscDesc
  # @rbs asc_or_desc: :asc | :desc
  def ascdesc(asc_or_desc)
    asc_or_desc
  end
end

AscDesc.new.ascdesc(:bad)
# => error: argument type mismatch at parameter `asc_or_desc' of
#    `ascdesc' on AscDesc: expected :asc | :desc, got :bad
```

`# @rbs name: T`, `#: () -> T`, `# @rbs return: T`, attribute `#:` casts, and `# @rbs @ivar: T` all flow into Rigor's RBS environment automatically — no `# rbs_inline: enabled` magic comment is needed (`# rbs_inline: disabled` opts a file out).

By default, Rigor uses the inline-RBS parser built into `rbs` 4.1+. Constructs only the `rbs-inline` gem supports (`# @rbs generic`, `# @rbs!`, `# @rbs inherits`, `# @rbs override`, own-line `# @rbs %a{…}`) are dropped with a `source-rbs-annotation-not-honoured` notice unless you install `rbs-inline` and configure:

```yaml
# .rigor.yml
plugins:
  - gem: rigor-rbs-inline
    config:
      reader: rbs-inline
```

Note the distinction between the two layers: `# @rbs` and `#:` comments are upstream inline-RBS syntax transcribed into ordinary RBS, whereas `%a{rigor:v1:…}` directives are Rigor-specific `RBS::Extended` annotations that can live in `.rbs` files or inside inline-RBS `#:` / `# @rbs %a{...}` comments in `.rb` files.

Key edge cases:

- **Top-level `def`**: wrap methods in a `class` or `module` for inline annotations to take effect.
- **Parse failures**: surface as `source-rbs-synthesis-failed` (`:info`) and fall back gracefully.
- **Overlap with `sig/`**: if one signature refines the other (`Symbol` vs `:asc | :desc`), the more precise one binds silently. If they contradict (`String` vs `Integer`), `.rbs` wins and Rigor reports `rbs.contradicting-signature`. If Rigor cannot tell, `.rbs` wins with a `source-rbs-annotation-not-honoured` `:info` notice.

Full plugin options are in [`docs/manual/plugins/rigor-rbs-inline.md`](../manual/plugins/rigor-rbs-inline.md).

## Falling back to `untyped`

When a signature involves a type RBS cannot express, use `untyped`:

```rbs
def deserialize: (String) -> untyped
```

Rigor stays silent on `untyped` receivers. Reserve it for genuinely dynamic boundaries (`eval`, deserialisation, plugin entry points).

## When RBS cannot help — the plugin escape hatch

When a method's return type depends on the **shape of its arguments at runtime** (`Lisp.eval([:+, 1, 2])` vs `Lisp.eval([:<, 1, 2])`), no RBS signature can express it. That is what plugins are for — see [Chapter 9](09-plugins.md) and [examples/](../../examples/README.md).

## What's next

Chapter 8 covers reading diagnostics: what each rule family claims, why one fires or stays silent, and which layer to use to quiet it.
