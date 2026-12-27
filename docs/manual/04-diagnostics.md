# Diagnostics

When `rigor check` finds a problem it reports a **diagnostic**: a
file, line, column, severity, rule ID, and message. This page is the
reference for the rule catalogue, severity model, and suppression; see
[handbook chapter 8](../handbook/08-understanding-errors.md) for the
reasoning behind each rule.

## Rule IDs

Every rule has a two-segment `family.rule` identifier:

| Family | Covers |
| --- | --- |
| `call` | Call sites — undefined methods, arity, argument types, nil receivers. |
| `flow` | Control-flow proofs — always-raises, dead branches, constant conditions. |
| `def` | Method definitions — return types, ivar writes, visibility. |
| `global` | Writes to special globals — rejected values, read-only variables. |
| `assert` | `assert_type` checks. |
| `dump` | `dump_type` notices. |
| `suppression` | Unused, unknown, or empty `# rigor:disable` markers. |
| `static` | Unused return values (`static.value-use.void`). |
| `effect` | Effect envelope exceeded, Liskov widened, unknown labels. |
| `rbs` / `rbs_extended` | Contradicting RBS signatures and `RBS::Extended` conformance. |
| `plugin` | Plugin API surface notices (`plugin.api-surface`). |

Every diagnostic prints its ID in brackets (`[call.undefined-method]`).
Non-rule diagnostics (parse, path, or internal errors) carry no bracket
and cannot be suppressed. Run `rigor explain <rule>` for the full
catalogue entry (or `rigor explain` to list all active rules).

### Catalogue

Each built-in rule has a stable anchor (`#rule-<family>-<name>`, dots
as dashes) used by `--format json`'s `documentation_url` and
`rigor explain`. The `Evidence` column is Rigor's confidence that a
firing is a true positive ([Evidence tier](#evidence-tier)).
`rbs_extended.unsatisfied-conformance` is an `rbs_extended`-family rule
rather than a built-in (`rigor explain` does not resolve it and it has
no `documentation_url`).

| Rule | Fires when | Evidence |
| --- | --- | --- |
| <a id="rule-call-undefined-method"></a>`call.undefined-method` | The method is not defined on the receiver's statically known class. | high |
| <a id="rule-call-self-undefined-method"></a>`call.self-undefined-method` | An implicit-self call resolves to no method on a closed standalone class. Ships `off`; opt in via `severity_overrides`. | low |
| <a id="rule-call-wrong-arity"></a>`call.wrong-arity` | The positional-argument count matches no signature. | high |
| <a id="rule-call-block-not-accepted"></a>`call.block-not-accepted` | A block is passed to a method whose `def` declares `&nil` (Ruby 4.1), which raises `ArgumentError`. | high |
| <a id="rule-call-argument-type-mismatch"></a>`call.argument-type-mismatch` | An argument's type provably violates the parameter contract. | high |
| <a id="rule-call-possible-nil-receiver"></a>`call.possible-nil-receiver` | The receiver is `T \| nil` and the method is not defined on `NilClass`. | high |
| <a id="rule-call-raise-non-exception"></a>`call.raise-non-exception` | A `raise` / `fail` argument's concrete type is provably not an Exception class/instance, String, or `#exception` object. | high |
| <a id="rule-call-deprecated-ruby2-keywords"></a>`call.deprecated-ruby2-keywords` | A call to Ruby 4.1-deprecated `ruby2_keywords` helpers when `target_ruby` is explicitly `"4.1"` or later (`info` under `lenient`, `warning` under `balanced`, `error` under `strict`). | high |
| <a id="rule-call-deprecated-string-crypt"></a>`call.deprecated-string-crypt` | A call to Ruby 4.1-deprecated `String#crypt` (removed in Ruby 4.2) when `target_ruby` is explicitly `"4.1"` or later (`info` under `lenient`, `warning` under `balanced`, `error` under `strict`). | high |
| <a id="rule-call-unresolved-toplevel"></a>`call.unresolved-toplevel` | A top-level implicit-self call resolves against no same-file `def`, `pre_eval:` patch, or `Kernel` / `Object` method. | low |
| <a id="rule-flow-always-raises"></a>`flow.always-raises` | The expression provably raises on every reachable path. | high |
| <a id="rule-flow-unreachable-branch"></a>`flow.unreachable-branch` | An `if` / `unless` / ternary branch is statically dead. | high |
| <a id="rule-flow-always-truthy-condition"></a>`flow.always-truthy-condition` | A condition is provably always truthy or always falsey. | medium |
| <a id="rule-flow-dead-assignment"></a>`flow.dead-assignment` | A local is written but never read in the same method. | medium |
| <a id="rule-flow-unreachable-clause"></a>`flow.unreachable-clause` | A `case`/`when` or `case`/`in` clause is statically dead (disjoint subject type or already exhausted). | medium |
| <a id="rule-flow-duplicate-hash-key"></a>`flow.duplicate-hash-key` | A Hash literal repeats a literal key (symbol, plain string, integer, float, `true`/`false`/`nil`), silently overwriting the earlier entry. | high |
| <a id="rule-flow-return-in-ensure"></a>`flow.return-in-ensure` | An explicit `return` appears inside an `ensure` clause (excluding nested `def`, lambdas, or `define_method` blocks). | high |
| <a id="rule-flow-shadowed-rescue-clause"></a>`flow.shadowed-rescue-clause` | A `rescue` clause can never run because an earlier clause catches a superclass or the same class. | high |
| <a id="rule-def-return-type-mismatch"></a>`def.return-type-mismatch` | The method body's result violates its declared RBS return type. | medium |
| <a id="rule-def-ivar-write-mismatch"></a>`def.ivar-write-mismatch` | An instance variable write disagrees with its first write and is not admitted by an RBS `@x: T` / `attr_*` declaration (Rails actions are isolated per action). | high |
| <a id="rule-def-method-visibility-mismatch"></a>`def.method-visibility-mismatch` | An explicit-receiver call reaches a private method. | high |
| <a id="rule-def-override-visibility-reduced"></a>`def.override-visibility-reduced` | An override reduces the visibility it inherits from a project-defined ancestor. | high |
| <a id="rule-def-override-return-widened"></a>`def.override-return-widened` | An override's declared return type widens the inherited return (covariance). | high |
| <a id="rule-def-override-param-narrowed"></a>`def.override-param-narrowed` | An override narrows an inherited parameter type (contravariance). | high |
| <a id="rule-global-write-type-mismatch"></a>`global.write-type-mismatch` | A special global (`$/`, `$;`, `$~`, `$0`, `$.`, `$stdout`, etc.) is assigned a literal its setter rejects (`warning` under `lenient`). | high |
| <a id="rule-global-readonly-write"></a>`global.readonly-write` | A read-only special global (`$!`, `$$`, `$?`, `$:`, `$LOAD_PATH`, etc.) is written, raising `NameError`. Error in every profile. | high |
| <a id="rule-static-value-use-void"></a>`static.value-use.void` | A `-> void` return value is used in a value context. Off by default; enabled via the `use-of-void-value` bleeding-edge feature. | high |
| <a id="rule-plugin-api-surface"></a>`plugin.api-surface` | Plugin code (`Rigor::Plugin::Base`) calls a non-interface member on a `Rigor::Plugin` interface-typed value. Off by default; enabled via `plugin-api-surface` or `severity_overrides`. | high |
| <a id="rule-effect-envelope-exceeded"></a>`effect.envelope-exceeded` | A method's proven effect labels exceed its declared `%a{pure}` or `%a{rigor:v1:effect …}` envelope. | high |
| <a id="rule-effect-liskov-widened"></a>`effect.liskov-widened` | An override's behaviour or declared envelope is wider than the envelope on the ancestor method it overrides. | high |
| <a id="rule-effect-unknown-label"></a>`effect.unknown-label` | An effect envelope or `effects.tolerated:` list names a typoed or unknown label, causing the tag to read as unbounded. | high |
| <a id="rule-effect-annotations-unchecked"></a>`effect.annotations-unchecked` | **Retired in v0.5.0; never fires.** Retained as a known ID so existing config/suppression tokens still load. | — |
| <a id="rule-rbs-contradicting-signature"></a>`rbs.contradicting-signature` | A method's `sig/` RBS and inline `# @rbs` / `#:` annotation (or a member-level refinement) provably contradict. Error in every profile. | high |
| <a id="rule-suppression-unknown-rule"></a>`suppression.unknown-rule` | A `# rigor:disable[-file]` comment names an unknown rule (`plugin.` tokens are exempt). | high |
| <a id="rule-suppression-empty"></a>`suppression.empty` | A `# rigor:disable[-file]` comment lists no rules. | high |
| <a id="rule-suppression-unknown-marker"></a>`suppression.unknown-marker` | A comment uses an unrecognised marker such as `# rigor:disable-next-line` or `# rigor:enable`. | high |
| <a id="rule-suppression-unused"></a>`suppression.unused` | A `# rigor:disable[-file]` comment or rule suppressed nothing that could have fired at that site. | high |
| <a id="rule-rbs_extended-unsatisfied-conformance"></a>`rbs_extended.unsatisfied-conformance` | A class declares `%a{rigor:v1:conforms-to _Interface}` in RBS but is missing a required method. | — |
| <a id="rule-assert-type-mismatch"></a>`assert.type-mismatch` | An `assert_type` expectation does not match the inferred type. | high |
| <a id="rule-dump-type"></a>`dump.type` | A `dump_type` call — informational, prints the inferred type. | — |

Run `rigor explain <rule>` for full firing conditions and exemptions.
`RUBY_VERSION` / `RUBY_ENGINE` / default-gem `X::VERSION` guards fold
against the **running** Ruby interpreter, never `target_ruby` (except
Ruby-deprecation rules such as
[`call.deprecated-ruby2-keywords`](#rule-call-deprecated-ruby2-keywords),
which read an explicit `target_ruby`): their dead arm is elided without
firing `flow.unreachable-branch` or `flow.always-truthy-condition` (see
[Version-guard condition folding](../type-specification/control-flow-analysis.md#version-guard-condition-folding)).
Because Ruby 4.0 and 4.1 hosts can therefore differ on `RUBY_VERSION`
guards, run Rigor on the matching Ruby and pin Rigor's Ruby in CI
([Running Rigor in CI](11-ci.md)) when identical diagnostics are
required.

## Evidence tier

Each rule carries an **evidence tier** reflecting Rigor's confidence
that a firing is a true positive (orthogonal to severity and profile;
read via `rigor explain <rule>` or `--format json`):

| Tier | Meaning |
| --- | --- |
| `high` | Fires only on concrete, statically known types with no metaprogramming escape; almost always a real issue. |
| `medium` | Rests on a flow- or inference-level proof with a documented false-positive envelope. |
| `low` | A resolution- or coverage-gap signal that often reflects missing context (e.g. an unanalysed file or `pre_eval:` need). |

## Severity profiles

Each rule has an authored severity re-stamped by `severity_profile:`:

| Profile | Stance |
| --- | --- |
| `lenient` | Only proven diagnostics are `error`; uncertain ones drop to `warning` / `info`. |
| `balanced` *(default)* | Most rules `error`; `dump.type` `info`; uncertain rules `warning`. |
| `strict` | Nearly every rule is `error` (except opt-in `off` rules, `flow.unreachable-clause`, `effect.unknown-label`, `suppression.*` as `warning`, and `effect.annotations-unchecked` as `info`). |

Under `balanced`, non-`error` rules are:

| Severity | Rules |
| --- | --- |
| `warning` | `call.unresolved-toplevel`, `call.deprecated-ruby2-keywords`, `call.deprecated-string-crypt`, `def.ivar-write-mismatch`, `def.return-type-mismatch`, `def.override-visibility-reduced`, `def.override-return-widened`, `def.override-param-narrowed`, `flow.unreachable-branch`, `flow.always-truthy-condition`, `flow.dead-assignment`, `flow.duplicate-hash-key`, `flow.return-in-ensure`, `flow.shadowed-rescue-clause`, `suppression.unknown-rule`, `suppression.empty`, `suppression.unknown-marker`, `rbs_extended.unsatisfied-conformance`, `effect.envelope-exceeded`, `effect.liskov-widened` |
| `info` | `flow.unreachable-clause`, `dump.type`, `suppression.unused`, `effect.unknown-label`, `effect.annotations-unchecked` |
| `off` | `call.self-undefined-method`, `static.value-use.void`, `plugin.api-surface` |

For finer control, `severity_overrides:` maps a rule ID, family, or
`plugin.<id>[.<rule>]` to `error`, `warning`, `info`, or `"off"` (quote
YAML barewords `off` / `on`). A rule override beats a family override;
`plugin_loader.load-error` / `plugin_loader.runtime-error` also answer
to bare `load-error` / `runtime-error`.

```yaml
severity_profile: balanced
severity_overrides:
  flow.always-truthy-condition: "off"
  call: warning
```

## Machine-readable output (`--format json`)

`rigor check --format json` emits structured diagnostics so consumers
filter on fields directly rather than parsing `message`:

| Field | Present | Meaning |
| --- | --- | --- |
| `path` / `line` / `column` | always | Location (1-based). |
| `severity` | always | `error` / `warning` / `info`. |
| `rule` | always (`null` for parse / internal errors) | The `family.rule` ID. |
| `source_family` | always | `builtin`, `rbs_extended`, `generated.*`, or `plugin.<id>`. |
| `message` | always | Human-readable text (presentation, not contract). |
| `receiver_type` | when applicable | Called receiver's displayed type. |
| `method_name` | when applicable | Called / defined method name. |
| `project_definition_site` | `call.undefined-method` monkey-patch | `path:line` of project definition. |
| `evidence_tier` | built-in rules with a tier | `high` / `medium` / `low`. |
| `documentation_url` | built-in rules | Stable URL to this catalogue. |

### Coverage block (`--coverage`)

`rigor check --coverage` adds a top-level `coverage` object (off by
default; runs a second precision pass) mirroring `rigor coverage`'s
`summary` plus `scan_files` (`precise_count`, `precise_ratio`,
`dynamic_opaque_count`, `dynamic_opaque_ratio`, `expressions_typed`,
`parse_errors`). In text mode it prints a one-line summary.

For an aggregated view of calls per class/method (with literal receivers
folded to their class), use [`rigor triage`](02-cli-reference.md).

## Suppressing a diagnostic

Three composable layers, from narrowest to broadest:

1. **In-source, one line:** `# rigor:disable <rules>` as the first
   thing in a trailing or whole-line comment (`## rigor:disable` and
   `=begin`/`=end` blocks are ignored). Accepts qualified IDs, family
   wildcards (`call`, `flow`, `def`, `assert`, `dump`, `global`,
   `suppression`, `static`, `effect`, `pre-eval`), `all` (built-ins
   only), or `plugin.<id>[.<rule>]` (never bare plugin rule names).
   Invalid or idle markers trigger `suppression.unknown-rule`,
   `suppression.empty`, `suppression.unknown-marker`, or
   `suppression.unused`.
2. **In-source, whole file:** `# rigor:disable-file <rules>` anywhere in
   the file (`all` silences all built-in rules).
3. **Project-wide (`disable:`):**

```yaml
disable:
  - flow.dead-assignment
  - plugin.shoulda-matchers.unknown-column
  - plugin.rails-i18n
```

`disable: [all]` turns off every built-in check rule (including
`effect.*`), but never plugin diagnostics or run-level `.rigor.yml`
rows (`plugin_loader.*`, `dynamic.dependency-source.*`,
`rbs.coverage.*`, `plugin_trust.*`, `pool-degraded`) — silence those
via `severity_overrides:` set to `"off"` or a [baseline](06-baseline.md).
Path and parse errors cannot be suppressed. Prefer a
[baseline](06-baseline.md) for a known backlog so new occurrences still
surface.
