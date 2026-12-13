# Diagnostics

When `rigor check` finds a problem it reports a **diagnostic**:
a file, a line and column, a severity, a rule ID, and a
message. This page is the reference for the rule catalogue,
the severity model, and suppression. For the *reasoning*
behind each rule, see
[handbook chapter 8](../handbook/08-understanding-errors.md).

## Rule IDs

Every rule has a two-segment `family.rule` identifier:

| Family | Covers |
| --- | --- |
| `call` | Call sites — undefined methods, arity, argument types, nil receivers. |
| `flow` | Control-flow proofs — always-raises, dead branches, constant conditions. |
| `def` | Method definitions — return types, ivar writes, visibility. |
| `global` | Writes to special globals — a value the setter rejects, a read-only variable. |
| `assert` | `assert_type` checks. |
| `dump` | `dump_type` notices. |
| `suppression` | Unused, unknown, or empty `# rigor:disable` markers. |
| `static` | Unused return values (`static.value-use.void`). |
| `effect` | Effect envelope exceeded, Liskov widened, unknown labels. |
| `rbs` / `rbs_extended` | Contradicting RBS signatures and `RBS::Extended` conformance. |
| `plugin` | Plugin API surface notices (`plugin.api-surface`). |

Every diagnostic carries its identifier in brackets at the end of the
line, so the ID you need for `# rigor:disable`, for `disable:` and for
`severity_profile:` is the one you are already looking at:

```text
app/user.rb:11:3: error: undefined method `lenght' for "hello" [call.undefined-method]
```

A diagnostic no rule produced — a parse error, a path error, an
internal analyzer error — has nothing to suppress and carries no
bracket.

`rigor explain <rule>` prints the full catalogue entry for any
built-in rule ID; `rigor explain` with no argument lists them all.

### Catalogue

Each built-in rule has a stable per-rule anchor on this page
(`#rule-<family>-<name>`, dots written as dashes) — the
`documentation_url` field in `--format json` and `rigor explain`'s
`Documentation:` line both point here, at this chapter's published
copy on <https://rigor.typedduck.fail/manual/04-diagnostics/>. The `Evidence` column is
Rigor's confidence that a firing is a true positive (see
[Evidence tier](#evidence-tier) below). The one exception is
`rbs_extended.unsatisfied-conformance`, an `rbs_extended`-family rule
rather than a built-in: `rigor explain` does not resolve it and it
carries no `documentation_url`.

| Rule | Fires when | Evidence |
| --- | --- | --- |
| <a id="rule-call-undefined-method"></a>`call.undefined-method` | The method is not defined on the receiver's statically known class. | high |
| <a id="rule-call-self-undefined-method"></a>`call.self-undefined-method` | An implicit-self call (no receiver) resolves to no method on a confidently-closed standalone class. Ships `:off`; opt in via `severity_overrides`. | low |
| <a id="rule-call-wrong-arity"></a>`call.wrong-arity` | The positional-argument count matches no signature. | high |
| <a id="rule-call-argument-type-mismatch"></a>`call.argument-type-mismatch` | An argument's type provably violates the parameter contract. | high |
| <a id="rule-call-possible-nil-receiver"></a>`call.possible-nil-receiver` | The receiver is `T \| nil` and the method is not defined on `NilClass`. | high |
| <a id="rule-call-raise-non-exception"></a>`call.raise-non-exception` | A `raise` / `fail` argument's concrete type is provably not an Exception class, an Exception instance, a String, or an object defining `#exception` — a runtime `TypeError`. | high |
| <a id="rule-call-deprecated-ruby2-keywords"></a>`call.deprecated-ruby2-keywords` | A call to the `ruby2_keywords` family Ruby 4.1 deprecates: `Module#ruby2_keywords`, top-level `ruby2_keywords` and `Proc#ruby2_keywords` (removed in Ruby 4.4), or `Hash.ruby2_keywords_hash?` and `Hash.ruby2_keywords_hash` (removed in Ruby 4.5), directly or through `send` with a literal Symbol. Runs only when `.rigor.yml` sets `target_ruby` explicitly to `"4.1"` or later: the default, an older version and `"latest"` report nothing, because on Ruby 4.0 the call is correct. Not reported when a project or `pre_eval:` file defines a method by the same name, inside a block at the top level, an `instance_eval` / `instance_exec` block or an instance method of a class or module, or where a `RUBY_VERSION` guard rules the call out on the stated Ruby or cannot be decided. `info` under `lenient`, `warning` under `balanced`, `error` under `strict`. | high |
| <a id="rule-call-unresolved-toplevel"></a>`call.unresolved-toplevel` | A top-level implicit-self call resolves against no same-file `def`, `pre_eval:` patch, or `Kernel` / `Object` method. | low |
| <a id="rule-flow-always-raises"></a>`flow.always-raises` | The expression provably raises on every reachable path. | high |
| <a id="rule-flow-unreachable-branch"></a>`flow.unreachable-branch` | An `if` / `unless` / ternary branch is statically dead. | high |
| <a id="rule-flow-always-truthy-condition"></a>`flow.always-truthy-condition` | A condition is provably always truthy or always falsey. | medium |
| <a id="rule-flow-dead-assignment"></a>`flow.dead-assignment` | A local is written but never read in the same method. | medium |
| <a id="rule-flow-unreachable-clause"></a>`flow.unreachable-clause` | A `case`/`when` or `case`/`in` clause is statically dead — its subject type is disjoint with the pattern, or a prior clause already exhausted the subject. | medium |
| <a id="rule-flow-duplicate-hash-key"></a>`flow.duplicate-hash-key` | A Hash literal repeats a literal key (symbol, plain string, integer, float, `true`/`false`/`nil`) — the last entry silently overwrites the earlier one at runtime. Literal keys only; symbol vs string and `1` vs `1.0` never collide, and interpolated / constant / computed keys are never compared. A `**splat` between two identical literal keys does not rescue the pair. | high |
| <a id="rule-flow-return-in-ensure"></a>`flow.return-in-ensure` | An explicit `return` inside an `ensure` clause — it overrides the method's in-flight return value and silently swallows any in-flight exception. A `return` in a nested `def`, lambda (also `self.lambda`, `Kernel.lambda`, and `send(:lambda, …)` / `__send__(:lambda, …)` with a literal name on any receiver), or method-defining block (`define_method` / `define_singleton_method` with any receiver, also `send(:define_method, …)` with a literal name) inside the `ensure` does not fire (it exits that inner frame). | high |
| <a id="rule-flow-shadowed-rescue-clause"></a>`flow.shadowed-rescue-clause` | A `rescue` clause can never run because an earlier clause of the same chain already catches a superclass (or the same class) of every exception class it names. | high |
| <a id="rule-def-return-type-mismatch"></a>`def.return-type-mismatch` | The method body's result violates its declared RBS return type. | medium |
| <a id="rule-def-ivar-write-mismatch"></a>`def.ivar-write-mismatch` | An instance variable is written with a type disagreeing with its first write, unless its RBS declaration (`@x: T` or an `attr_*` member) admits both writes. A write in a block whose `self` is provably another object (`Other.new.instance_eval { @x = 1 }`, `Class.new { … }`, `X.class_eval { … }`, a `class << obj` body) sets that object's variable and is not compared. With `rigor-actionpack` or `rigor-actionmailer` loaded, writes in two different actions of a controller or mailer are not compared, since Rails runs one action per instance. A write in a private or protected helper, `initialize` or the same action still is, and so is one in a callback target or `helper_method` that a macro in the same file names. A public method named only by a macro in another file or a concern, or reached through a lambda callback, counts as an action, and so does an action another action calls. | high |
| <a id="rule-def-method-visibility-mismatch"></a>`def.method-visibility-mismatch` | An explicit-receiver call reaches a private method. | high |
| <a id="rule-def-override-visibility-reduced"></a>`def.override-visibility-reduced` | An override reduces the visibility it inherits from a project-defined ancestor. | high |
| <a id="rule-def-override-return-widened"></a>`def.override-return-widened` | An override's declared return type widens the inherited return (covariance). | high |
| <a id="rule-def-override-param-narrowed"></a>`def.override-param-narrowed` | An override narrows an inherited parameter type (contravariance). | high |
| <a id="rule-global-write-type-mismatch"></a>`global.write-type-mismatch` | A special global is assigned a literal its setter rejects, so the write raises `TypeError` every time it runs. `$/`, `$-0`, `$,` and `$\` take only a String or nil (`$/ = 1` and `$/ = /x/` report). `$;` and `$-F` take a String, a Regexp, nil, or an object with `to_str`. `$~` takes a MatchData or nil. `$0` and `$PROGRAM_NAME` take a String or an object with `to_str`, so `$0 = nil` and `$0 = :name` report. `$.` takes an Integer, a Float, or an object with `to_int`, so `$. = "3"` reports and `$. = 3r` does not. `$-i` takes a String, nil, false, or an object with `to_str`. `$stdout`, `$>` and `$stderr` take anything that responds to `write`: `$stdout = 1` reports, `$stdout = StringIO.new` does not. Ruby's setter decides, not the global's RBS type. Only a value written as a literal is judged — a number, a string, a symbol, an array, a hash or a regexp literal (interpolated or not), or `nil`, `true` or `false` — so a variable, a method call or a constant never reports, whatever its type. A literal stays silent when your program defines the method the setter asks for (`write`, `to_str`, `to_int`) or a `method_missing` / `respond_to_missing?` / `respond_to?` anywhere, in any spelling and on any class — Rigor cannot always tell which objects such a definition reaches, so it does not try — or when a top-level `include` / `extend` or an ancestor's `include` names a module Rigor has no RBS for. For `$stdout`, `$>` and `$stderr` it also stays silent where a `using` is in effect for a refinement that may add `write`. `$/`, `$-0`, `$,`, `$\` and `$~` accept only their classes, so none of that silences them. A write to `$stdin` is never checked, and a special any file aliases (`alias $stdout $out`, including a `pre_eval:` file) is exempt. `warning` under `lenient`. | high |
| <a id="rule-global-readonly-write"></a>`global.readonly-write` | A read-only special global is written — `$!`, `$$`, `$?`, `$<`, `$FILENAME`, `$*`, `$:` / `$LOAD_PATH` / `$-I`, `$"` / `$LOADED_FEATURES`, `$-W`, `$-p`, `$-l` or `$-a` — which raises `NameError` whatever the value. Covers `$g = value`, `$g += value` and a multiple-assignment target. `$LOAD_PATH ||= []` never writes and `$LOAD_PATH << dir` is a method call, so neither fires. A special any file aliases (`alias $! $err`) is exempt. An error in every profile. | high |
| <a id="rule-static-value-use-void"></a>`static.value-use.void` | A value recovered from an author-declared `-> void` return is used in value context (an assignment right-hand side, a call receiver, or a call argument). Off by default; reaches a run only through the `use-of-void-value` bleeding-edge feature (ADR-100). A bare-statement `void` call and a legitimate `top` value both stay silent. | high |
| <a id="rule-plugin-api-surface"></a>`plugin.api-surface` | Plugin code (inside a class that inherits `Rigor::Plugin::Base`) calls a member that a `Rigor::Plugin` interface (`_Scope`, `_Environment`, `_Services`, `_FactStore`, `_Configuration`) does not declare, on a value that interface types: a hook's `scope`, `scope.environment`, and so on. The engine object answers the call today, but it is outside the plugin API Rigor promises to keep, so call a member the interface declares (`sig/rigor/plugin/interfaces.rbs`) or a public namespace instead. Off by default; reaches a run through the `plugin-api-surface` bleeding-edge feature (ADR-128), or a `severity_overrides:` key naming `plugin.api-surface` itself (a bare `plugin` key does not reach it). Calls of members every object has (`nil?`, `respond_to?`) and values that lost the interface type (a helper parameter with no signature, a join with an untyped value) stay silent; a call a `respond_to?` guard protects still reports. | high |
| <a id="rule-effect-envelope-exceeded"></a>`effect.envelope-exceeded` | A method performs an effect its declared envelope does not admit — its proven effect labels (its own body plus everything it calls) are not covered by the `%a{pure}` or `%a{rigor:v1:effect …}` bound written on it or on its class. It needs an envelope you wrote, and effect collection, which is on by default since v0.5.0 (`effects: false` turns both off). Positioned at the Ruby `def`. Unproven ("and possibly more") effects never fire, and a write into an object the method itself allocated carries no label, so no envelope rejects it. | high |
| <a id="rule-effect-liskov-widened"></a>`effect.liskov-widened` | An override escapes the envelope written on the method it overrides. A `PgRepo` is usable wherever a `Repo` is, so a `%a{rigor:v1:effect io.db}` on `Repo#find` binds `PgRepo#find` too: an implementation may be purer than the bound it inherits, never less pure. Either what the override *does* exceeds the inherited bound, or the envelope the override *declares for itself* is wider than it. Both sides must be authored — nothing fires unless someone wrote an envelope on the ancestor — and only subclassing counts, not `include`. Positioned at the override's `def`. Silent under `effects: false`. | high |
| <a id="rule-effect-unknown-label"></a>`effect.unknown-label` | An effect declaration names a label the registry does not know — a typo in an envelope (`%a{rigor:v1:effect io.bd}`), or a member of `effects.tolerated:`. The whole tag then reads as unbounded, so the declaration quietly stops doing anything; this says so. Positioned at the declaration: the `.rbs` line, the `.rb` line for an rbs-inline annotation, or the loaded configuration file (`.rigor.yml` when none was loaded) for a config value. `# rigor:disable` comments are not read out of `.rbs` or `.rigor.yml`, so use `disable:` or the baseline there. Only fires where the spelling is evidently meant to be a label (close to a known one, next to a known one, dotted, or retired) — a word nothing resembles stays silent, because you may be opening your own vocabulary. Silent under `effects: false`. | high |
| <a id="rule-effect-annotations-unchecked"></a>`effect.annotations-unchecked` | **Retired in v0.5.0; never fires.** Before v0.5.0 it reported signatures carrying `%a{pure}` / `%a{rigor:v1:effect …}` while `.rigor.yml` had no `effects:` block, so nothing checked them. Effect collection is now on by default, so those annotations are checked (`effect.envelope-exceeded`), and `effects: false` is a deliberate opt-out. The ID stays known, so a `disable:` entry, `severity_overrides:` key or `# rigor:disable` token naming it still loads and can be removed. | — |
| <a id="rule-rbs-contradicting-signature"></a>`rbs.contradicting-signature` | A method is declared both in your `sig/` and by an inline `# @rbs` / `#:` annotation, and the two provably contradict — no value or call satisfies both: in the return or a parameter every call must pass, the two types share no value (`::String` against `::Integer`). Only absolutely written Ruby core or stdlib classes count: a module such as `Comparable`, a class your project declares, a gem's class, or a relative name like plain `String` never does, or two keyword-free declarations accept positional counts that cannot meet, or one requires a keyword the other cannot take in any form. Overloads are paired by correspondence, not order. Also fires when a member-level `%a{rigor:v1:return: …}` / `%a{rigor:v1:param: …}` refinement shares no value with the type its own member declares. Positioned at the `.rbs` member; Rigor reads that declaration. A stale generated signature is the usual cause: regenerate it, or fix the annotation. Two declarations where one refines the other merge to the more precise one without a word, and a pair Rigor cannot rank drops the inline side with a `source-rbs-annotation-not-honoured` `:info` instead ([Precedence](plugins/rigor-rbs-inline.md#precedence)). An error in every profile. | high |
| <a id="rule-suppression-unknown-rule"></a>`suppression.unknown-rule` | A `# rigor:disable[-file]` comment names a rule that does not exist (typically a typo), so the suppression silently does nothing. `plugin.`-prefixed tokens are never flagged. | high |
| <a id="rule-suppression-empty"></a>`suppression.empty` | A `# rigor:disable[-file]` comment lists no rules, so it suppresses nothing. | high |
| <a id="rule-suppression-unknown-marker"></a>`suppression.unknown-marker` | A comment uses a suppression marker Rigor does not recognise — typically the RuboCop reflex `# rigor:disable-next-line <rule>` or `# rigor:enable <rule>`. Rigor's only markers are `# rigor:disable <rules>` (suppresses on its own line) and `# rigor:disable-file <rules>`, so the comment suppresses nothing. | high |
| <a id="rule-suppression-unused"></a>`suppression.unused` | A `# rigor:disable[-file]` comment, or one rule in it, suppressed nothing in this run. Only rules the run could have reported at that place are judged: a rule that is disabled or `off`, `all`, a `plugin.` or `pre-eval` token, the rules reported after per-file analysis (`effect.*`, `rbs.contradicting-signature`), and `call.self-undefined-method` (exempt for now, pending a check that every run shape agrees on it) stay silent. Only a marker naming `suppression.unused` itself silences it. | high |
| <a id="rule-rbs_extended-unsatisfied-conformance"></a>`rbs_extended.unsatisfied-conformance` | A class declares `%a{rigor:v1:conforms-to _Interface}` in its RBS but is missing a method the interface requires. Presence-based: only definitively-absent required methods fire. | — |
| <a id="rule-assert-type-mismatch"></a>`assert.type-mismatch` | An `assert_type` expectation does not match the inferred type. | high |
| <a id="rule-dump-type"></a>`dump.type` | A `dump_type` call — informational, prints the inferred type. | — |

Plugins may contribute further families and rules; `rigor
explain` lists whatever the active configuration loads.

`flow.unreachable-branch` and `flow.always-truthy-condition` fold
version guards — `RUBY_VERSION` / `RUBY_ENGINE` comparisons, and
`X::VERSION` for a default gem of the running Ruby — against the
Ruby interpreter running `rigor`, never `target_ruby`. The
diagnostic set is therefore host-dependent: the same file can fold
a different arm on Ruby 3.3 than on Ruby 4.0, and a project whose
CI pins a different Ruby than your workstation should expect the CI
run's result, not yours. See
[Version-guard condition folding](../type-specification/control-flow-analysis.md#version-guard-condition-folding)
for the exact foldable set.

## Evidence tier

Every rule in the catalogue above carries an **evidence tier** —
Rigor's own confidence that a firing is a *true positive*, derived
from the rule's firing gates. It is orthogonal to severity (impact) and to
the severity profile: the tier never changes whether a diagnostic
surfaces, it only routes attention.

| Tier | Meaning |
| --- | --- |
| `high` | Fires only on a concrete, statically-known type with no metaprogramming escape. Rigor's false-positive discipline has already filtered the uncertain cases, so a firing is almost always a real problem — a consumer can act on it (or a downstream classifier can trust it) without cross-checking another tool. |
| `medium` | Rests on a flow- or inference-level proof that inherits a documented false-positive envelope (loop / mutation / RBS-strictness modelling gaps, narrowed by the rule's *does not fire when* list). Usually right, but not literal-provable. |
| `low` | A resolution- or coverage-gap signal: a firing frequently reflects context the analyzer cannot see (an unanalyzed file, a metaprogramming patch) rather than a definite bug. Treat as "review this" — e.g. route `call.unresolved-toplevel` to a `pre_eval:` decision. |

Informational rules (`dump.type`) carry no tier. The per-rule tier
is the single source of truth in the rule catalogue — read it with
`rigor explain <rule>` or `rigor explain --format json`, and it is
echoed on each diagnostic in `rigor check --format json` (below).

## Severity profiles

Each rule emits with an authored severity, then a **profile**
re-stamps it for the run. Three profiles, set with the
`severity_profile:` config key:

| Profile | Stance |
| --- | --- |
| `lenient` | Only proven diagnostics are errors; uncertain ones drop to `warning` / `info`. For incremental adoption on legacy code. |
| `balanced` *(default)* | Most rules `error`; `dump.type` `info`; uncertain rules `warning`. |
| `strict` | Nearly every rule is an `error`. The exceptions: `call.self-undefined-method`, `static.value-use.void` and `plugin.api-surface` stay `off` (all three opt-in only), `flow.unreachable-clause` stays `warning` pending its false-positive gate, `effect.unknown-label` and the four `suppression.*` rules stay `warning`, and the retired `effect.annotations-unchecked` rule stays `info`. CI-friendly. |

Under `balanced`, the rules that do **not** emit as `error`
are:

| Severity | Rules |
| --- | --- |
| `warning` | `call.unresolved-toplevel`, `call.deprecated-ruby2-keywords`, `def.ivar-write-mismatch`, `def.return-type-mismatch`, `def.override-visibility-reduced`, `def.override-return-widened`, `def.override-param-narrowed`, `flow.unreachable-branch`, `flow.always-truthy-condition`, `flow.dead-assignment`, `flow.duplicate-hash-key`, `flow.return-in-ensure`, `flow.shadowed-rescue-clause`, `suppression.unknown-rule`, `suppression.empty`, `suppression.unknown-marker`, `rbs_extended.unsatisfied-conformance`, `effect.envelope-exceeded`, `effect.liskov-widened` |
| `info` | `flow.unreachable-clause`, `dump.type`, `suppression.unused`, `effect.unknown-label`, `effect.annotations-unchecked` |
| `off` | `call.self-undefined-method`, `static.value-use.void`, `plugin.api-surface` |

Everything else emits as `error`. For one rule under all three
profiles, `rigor explain <rule>` prints `Authored severity:` and
`Severity by profile:` — that output is generated from the rule
catalogue itself, so it is the per-rule source of truth.

For finer control, `severity_overrides:` maps a rule ID or a
family to one of `error`, `warning`, `info`, or `off`:

```yaml
severity_profile: balanced
severity_overrides:
  flow.always-truthy-condition: off
  call: warning
```

A rule-specific override beats a family override. `off` drops
the diagnostic from the result entirely, which makes
`severity_overrides:` the lighter-touch sibling of `disable:`
below — both silence a rule; the override reads as "this one
rule, at this severity" alongside the rest of the profile.

A plugin's diagnostic is named by its qualified ID, as in `disable:`:
`plugin.<id>.<rule>` for one rule (`plugin.rails-i18n.load-error: off`),
or `plugin.<id>` for every row of that plugin. A bare rule or a family
never reaches a plugin's row, so `load-error: off` leaves each plugin's
own `load-error` alone. The plugin loader's rows are
`plugin_loader.load-error` and `plugin_loader.runtime-error`, which also
answer to the bare `load-error` / `runtime-error`. `rigor check` warns
about a key it can tell reaches no row.

YAML reserves the bareword `off` as a boolean. If an override
that names it seems not to apply, quote it — `"off"` — and the
same for `on`.

## Machine-readable output (`--format json`)

`rigor check --format json` emits the diagnostics as a JSON
document for editors, CI, and AI agents. Each diagnostic is an
object with **stable, structured fields** — so a consumer filters
and groups on them directly and **never parses the human-readable
`message`** (the wording is presentation, not contract, and may be
reworded in a minor release):

| Field | Present | Meaning |
| --- | --- | --- |
| `path` / `line` / `column` | always | Location (1-based line and column). |
| `severity` | always | `error` / `warning` / `info`. |
| `rule` | always (`null` for parse / internal errors) | The `family.rule` ID. |
| `source_family` | always | `builtin`, `rbs_extended`, `generated.*`, or `plugin.<id>`. |
| `message` | always | Human-readable text — *presentation, not contract*. |
| `receiver_type` | when the rule has a receiver | The called receiver's displayed type (`String`, `Array[User]`, …). |
| `method_name` | when the rule has a method | The called / defined method name. |
| `project_definition_site` | `call.undefined-method` monkey-patch case | `path:line` where the project itself defines the method (ADR-17). |
| `evidence_tier` | built-in rules with a tier | `high` / `medium` / `low` — Rigor's confidence the firing is a true positive ([Evidence tier](#evidence-tier)). |
| `documentation_url` | built-in rules | A stable URL to the rule's entry in this catalogue. |

`evidence_tier` lets a consumer prioritise without re-deriving
confidence — e.g. surface only `high` firings in a strict CI gate,
or route `low` firings to a human review queue:

```sh
# only the high-confidence diagnostics
rigor check --format json \
  | jq '[.diagnostics[] | select(.evidence_tier == "high")]'
```

### Coverage block (`--coverage`)

`rigor check --coverage` adds a top-level `coverage` object so a single
run reports both *what fired* and *how much of the analyzed surface
Rigor could type* — useful when a large diagnostic count raises the
question "did it analyze all my files, or only a few?". The block
mirrors the `summary` of `rigor check`'s sibling
[`rigor coverage`](02-cli-reference.md#rigor-coverage) (same
precision-tier vocabulary), plus `scan_files`:

```jsonc
"coverage": {
  "scan_files":            203,
  "parse_errors":          0,
  "expressions_typed":     18394,
  "precise_count":         9847,
  "precise_ratio":         0.535,
  "dynamic_opaque_count":  8547,
  "dynamic_opaque_ratio":  0.465
}
```

It is **off by default** — computing it is a second precision pass over
the analyzed files — so the default check path's cost is unchanged. In
text mode `--coverage` prints a one-line summary instead. For the full
per-file / per-tier breakdown, run `rigor coverage` directly.

The `receiver_type` / `method_name` pair is populated by the
call-family rules and the method-level `def.*` rules. Group a run
by the called class and method with `jq`, no message parsing:

```sh
# every diagnostic that names a method, as {receiver, method, rule}
rigor check --format json \
  | jq '[.diagnostics[] | select(.method_name) | {receiver: .receiver_type, method: .method_name, rule}]'
```

The `check` stream is **faithful per-site** — a literal receiver
reports its literal type (`"hi"`, `42`). For the **aggregated**
view — counts per class/method across the whole run, with literal
receivers folded to their class — use
[`rigor triage`](02-cli-reference.md)'s `selectors` section.

## Suppressing a diagnostic

Three layers, from narrowest to broadest.

**In-source, one line.** A trailing comment suppresses the
named rules on that line:

```ruby
config.merge(extra)  # rigor:disable call.undefined-method
```

It accepts qualified IDs, family wildcards (`call`, `flow`, `def`, `assert`,
`dump`, `global`, `suppression`, `static`, `effect`, `pre-eval`), a
comma- or space-separated list, or `all`. A plugin's diagnostic
is reached only by its qualified ID as printed in brackets
(`plugin.shoulda-matchers.unknown-column`) or by the plugin's
whole family (`plugin.shoulda-matchers`); its bare rule
(`unknown-column`) and `all` leave it alone, because several
plugins share bare rules. The comment must sit
on the line the diagnostic points at; there is no
`disable-block` form, so an expression spread over several
lines needs the comment on each line that fires.

The marker has to be the **first thing in the comment** — a
whole-line `# rigor:disable …` or a trailing
`expr  # rigor:disable …`. A comment that merely quotes the
syntax, as this manual does throughout, is ordinary prose: it
suppresses nothing and warns about nothing. The same goes for a
doubled `## rigor:disable …` and for a marker written inside an
`=begin` / `=end` block — neither activates.

A marker that cannot work is flagged rather than silently
ignored: a token that names no known rule (a typo like
`call.undefined-metod`) fires
[`suppression.unknown-rule`](#rule-suppression-unknown-rule),
a bare marker with no rules at all fires
[`suppression.empty`](#rule-suppression-empty), and a marker
word outside Rigor's grammar (the RuboCop reflex
`# rigor:disable-next-line <rule>`, or `# rigor:enable`)
fires
[`suppression.unknown-marker`](#rule-suppression-unknown-marker)
— all `:warning` in every profile. Tokens under the `plugin.`
prefix are never flagged (plugin rule vocabularies load
dynamically), and the surveillance diagnostics are themselves
suppressible like any other rule.

A marker that worked once but no longer suppresses anything
fires [`suppression.unused`](#rule-suppression-unused) (`info`,
`warning` under `strict`): a line marker whose rule reported
nothing on its line, or a file marker whose rule reported
nothing in the file. When some rules in the marker are still
needed, only the idle ones are reported, each at its own
column. It judges only what the run could have reported: a rule
turned off by `disable:` or the severity profile, `all`, a
`plugin.` token, the rules reported after per-file analysis
(`effect.*`, `rbs.contradicting-signature`),
`call.self-undefined-method` (exempt for now, pending a check
that every run shape agrees on it), and a
family with such a member stay silent.
`all` and the `suppression` family do not silence it — name
`suppression.unused` in the marker to keep an idle one on
purpose.

**In-source, whole file.** `# rigor:disable-file <rules>`
anywhere in a file suppresses those rules for every line;
`# rigor:disable-file all` silences every built-in rule in the file
(a plugin's diagnostics need their qualified ID, as above). Convention is to
put it near the top — typically on a generated file, a fixture,
or a vendored snippet — but every comment in the file is
scanned, so any placement works.

The three layers **compose**: a file-scope marker does not
cancel a line-scope one, and a project-wide `disable:` still
applies to a file that carries neither.

**Project-wide.** The `disable:` config key turns rules off
across the whole run:

```yaml
disable:
  - flow.dead-assignment
```

`disable: [all]` turns off every built-in check rule, including the
`effect.*` rows, which are judged after the files are analysed.

A plugin's own diagnostics are turned off by their qualified ID —
`plugin.<id>.<rule>` for one rule, `plugin.<id>` for every rule
of that plugin:

```yaml
disable:
  - plugin.shoulda-matchers.unknown-column
  - plugin.rails-i18n
```

A bare rule (`unknown-column`, `load-error`) and `all` do not
reach them, so one plugin's suppression never hides another
plugin's finding of the same name.

The list does not reach the run-level rows reported at
`.rigor.yml` — a plugin that failed to load or raised in
`prepare` (`plugin_loader.*`), a `dependencies.source_inference:`
gem that did not resolve (`dynamic.dependency-source.*`), the
`rbs.coverage.*` notices, `plugin_trust.*`, `pool-degraded` —
under any spelling, `plugin_loader.load-error` included. Turn
those off with [`severity_overrides:`](#severity-profiles) set
to `off`, or record them in a [baseline](06-baseline.md).
In `severity_overrides:` the plugin loader's rows are
`plugin_loader.load-error` and `plugin_loader.runtime-error`, or the
bare `load-error` / `runtime-error` (the qualified key wins if both
are set); a bare key does not reach a
plugin's own row of the same name (`plugin.<id>.load-error`). `rigor check` warns when a
`disable:` entry names one of these rows, names no rule at all,
or names a plugin `plugins:` does not configure (see
[Config validation warnings](03-configuration.md#config-validation-warnings)).
A path or parse error, which has no rule ID, is always
reported.

For a *known backlog* you want to keep visible but not fail
on, prefer a [baseline](06-baseline.md) over a blanket
`disable:` — `disable:` also hides any new occurrences.
