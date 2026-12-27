# frozen_string_literal: true

require_relative "check_rules/rule_ids"

module Rigor
  module Analysis
    # Single-source-of-truth metadata table for every CheckRule the analyzer ships. Consumed by `rigor
    # explain <rule>` so users can read the same information the docs site eventually publishes without
    # leaving the terminal.
    #
    # Each entry carries:
    #
    # - `id` — canonical rule id (`call.undefined-method`).
    # - `summary` — single-line headline (≤ 80 chars).
    # - `fires_when` — bullet-shaped list of conditions that trigger the rule, in the order a reader can
    #   scan top-to-bottom.
    # - `does_not_fire_when` — explicit list of cases the rule intentionally skips. Useful for "why am I NOT
    #   seeing this diagnostic?" questions.
    # - `suppression` — short note on how to suppress (in-source `# rigor:disable` and the v0.1.2
    #   file-scope variant `# rigor:disable-file`, plus `.rigor.yml` `disable:`, apply to every rule, so
    #   the note covers any rule-specific nuance — e.g. unreachable-branch lives on the dead-branch line,
    #   not the predicate line).
    # - `severity_authored` — Symbol the rule emits with.
    # - `severity_by_profile` — Hash of `:lenient` / `:balanced` / `:strict` to the configured severity per
    #   profile, taken from `Configuration::SeverityProfile::PROFILES`.
    # - `evidence_tier` — `:high` / `:medium` / `:low` (or `nil` for informational helpers), Rigor's own
    #   confidence that a firing is a true positive, derived from the rule's firing gates. `:high` rules
    #   fire only on a concrete, statically-known type with no metaprogramming escape (Rigor's
    #   false-positive discipline has already filtered the uncertain cases); `:medium` rules rest on flow /
    #   inference proofs that inherit a documented FP envelope (loop / mutation / RBS-strictness modelling
    #   gaps); `:low` rules are resolution- or coverage-gap signals where a firing often reflects missing
    #   context rather than a definite bug. The tier routes a consumer's attention (and lets a downstream
    #   classifier promote a `:high` firing without cross-tool corroboration); it never feeds severity —
    #   that stays the `severity_profile:` decision.
    # - `since` — first version the rule shipped in.
    module RuleCatalog # rubocop:disable Metrics/ModuleLength
      # Stable documentation home for a built-in rule. `documentation_url` appends a per-rule fragment that
      # resolves to the rule's anchor in the published diagnostics catalogue; the page itself points at
      # `rigor explain <rule>` as the authoritative per-rule reference.
      #
      # The canonical docs host, deliberately NOT a `github.com/…/blob/<ref>/…` path (ADR-65 amendment,
      # #438): a git ref inside a frozen public contract is a mutable component, and the one that was
      # baked in here — `main`, a branch this repository has never had — made every emitted URL 404 from
      # the day the field shipped. A branch name rots on a rename and a tag only resolves once that tag
      # is pushed (so every unreleased build would emit 404s); the published site carries no ref at all.
      # The site renders `docs/manual/04-diagnostics.md` verbatim, `<a id="rule-…">` anchors included, so
      # the fragment half of the contract is unchanged.
      DOCUMENTATION_BASE = "https://rigor.typedduck.fail/manual/04-diagnostics/"

      class Entry < Data.define(:id, :summary, :fires_when, :does_not_fire_when,
                                :suppression, :severity_authored, :severity_by_profile,
                                :evidence_tier, :since)
        def aliases
          CheckRules::LEGACY_RULE_ALIASES.select { |_legacy, canonical| canonical == id }.keys
        end

        # Stable per-rule documentation URL (see {RuleCatalog.documentation_url}).
        def documentation_url
          RuleCatalog.documentation_url(id)
        end

        # Hash-shaped form for `--format=json` consumers. Keys are Strings so the payload is JSON-stable
        # without a transform pass. `evidence_tier` is omitted when nil (informational helpers carry no
        # confidence tier).
        def to_h
          base = {
            "id" => id,
            "aliases" => aliases,
            "summary" => summary,
            "fires_when" => fires_when,
            "does_not_fire_when" => does_not_fire_when,
            "suppression" => suppression,
            "severity_authored" => severity_authored.to_s,
            "severity_by_profile" => severity_by_profile.transform_keys(&:to_s).transform_values(&:to_s),
            "documentation_url" => documentation_url,
            "since" => since
          }
          base["evidence_tier"] = evidence_tier.to_s if evidence_tier
          base
        end
      end

      ENTRIES = {
        CheckRules::RULE_UNDEFINED_METHOD => Entry.new(
          id: CheckRules::RULE_UNDEFINED_METHOD,
          summary: "Method does not exist on the receiver's statically-known class.",
          fires_when: [
            "The call is `receiver.method(...)` with an explicit receiver.",
            "The receiver type resolves to `Type::Nominal` / `Singleton` / `Constant` / `Tuple` / `HashShape`.",
            "The receiver class is RBS-known (declared in the loaded environment).",
            "The user has not declared the method via `def` or recognised `define_method`.",
            "Neither the receiver class nor an ancestor's RBS sig declares the method."
          ],
          does_not_fire_when: [
            "Implicit-self calls (no receiver) — too noisy without per-method RBS for every helper.",
            "Receiver is `Dynamic[T]` / `Top` / `Union` — by definition the method set isn't enumerable.",
            "Receiver class is in the loader but its RBS definition cannot be built (constant aliases).",
            "Receiver class answers beyond any signature: a plugin-declared open receiver (ADR-26), or one " \
            "Rigor's bundled overlays name (`OpenStruct`, whose fields are per-instance singleton methods; " \
            "`ActiveSupport::Duration` and `ActiveSupport::Concern` when their gem overlay loads). Both sides " \
            "of the class are open, and an inherited Object / Kernel signature no longer decides " \
            "`call.wrong-arity` or `call.argument-type-mismatch` on it.",
            "The program may answer the call another way (#1722): a `method_missing` on the receiver's class or an " \
            "ancestor, in source or in RBS (#2792; an RBS `method_missing` on `BasicObject`, `Object` or " \
            "`Kernel` does not count); " \
            "a module mixed into either that defines the method (`Integer.include(Ext)` counts wherever " \
            "it is written); singleton methods given to the receiver local (`s.extend(M)`, " \
            "`define_singleton_method`, `class << s`); or, for a receiver typed by its class's name rather than a " \
            "literal, a project subclass that defines the method."
          ],
          suppression: "`# rigor:disable call.undefined-method` on the call line, " \
                       "or `disable: [\"call.undefined-method\"]` in `.rigor.yml`.",
          severity_authored: :error,
          severity_by_profile: { lenient: :error, balanced: :error, strict: :error },
          evidence_tier: :high,
          since: "0.0.1"
        ),

        CheckRules::RULE_SELF_UNDEFINED_METHOD => Entry.new(
          id: CheckRules::RULE_SELF_UNDEFINED_METHOD,
          summary: "Implicit-self call resolves to no method on a confidently-closed class.",
          fires_when: [
            "The call is an implicit-self call (no explicit receiver) inside a class body.",
            "The engine's own resolution (RBS dispatch + the user-class ancestor walk) found nothing.",
            "The enclosing class is a STANDALONE project class: no superclass and no `include`/`prepend`.",
            "It defines no `method_missing` and no dynamic `attr_*(*splat)` accessor.",
            "It is not a plugin-declared open receiver (ADR-26)."
          ],
          does_not_fire_when: [
            "The enclosing scope is a `module` (a mixin contract — methods may come from includers).",
            "The class has a superclass or mixes in a module (surface extends beyond this file — a later slice).",
            "`self` is `Dynamic` / top-level (the gradual guarantee), or the method exists via any project signal.",
            "Off in every shipped profile pending the external corpus FP gate — opt in via `severity_overrides:`."
          ],
          suppression: "`# rigor:disable call.self-undefined-method`, or enable/disable via " \
                       "`severity_overrides: { call.self-undefined-method: warning }` in `.rigor.yml`.",
          severity_authored: :warning,
          severity_by_profile: { lenient: :off, balanced: :off, strict: :off },
          # Off by default and metaprogramming-prone — a firing on a class whose real surface the
          # per-class scan cannot enumerate (C-extension, `class << self`, dynamic accessors) is the known
          # FP mode, so a firing is a candidate to review, not a high-confidence bug.
          evidence_tier: :low,
          since: "0.1.17"
        ),

        CheckRules::RULE_UNRESOLVED_TOPLEVEL => Entry.new(
          id: CheckRules::RULE_UNRESOLVED_TOPLEVEL,
          summary: "Top-level implicit-self call resolves against no def, pre_eval: patch, or Kernel method.",
          fires_when: [
            "The call is an implicit-self call (no receiver) at top level (outside any class / module body).",
            "Its name resolves against no same-file top-level `def`.",
            "No ADR-17 `pre_eval:` monkey-patch on `Object` / `Kernel` declares it.",
            "It is not a standard `Kernel` / `Object` private method (`puts`, `require`, `loop`, …)."
          ],
          does_not_fire_when: [
            "The call has an explicit receiver, or sits inside a `def` / `class` / `module` body (ADR-24 WD3 " \
            "stays lenient there).",
            "A project file defines the name via a top-level `def` or an Object/Kernel monkey-patch listed in " \
            "`.rigor.yml`'s `pre_eval:` (ADR-17).",
            "The name is a Kernel/Object method visible in the loaded RBS environment."
          ],
          suppression: "`# rigor:disable call.unresolved-toplevel` on the call line, or list the defining " \
                       "file in `.rigor.yml`'s `pre_eval:` so the analyzer sees the top-level `def` / patch.",
          severity_authored: :warning,
          severity_by_profile: { lenient: :off, balanced: :warning, strict: :error },
          # A firing is frequently a resolution gap — the defining file is not in the analyzed set or
          # injects the method via a metaprogramming patch the analyzer does not see — rather than a
          # definite typo, so it routes to the `pre_eval:` review path.
          evidence_tier: :low,
          since: "0.1.14"
        ),

        CheckRules::RULE_WRONG_ARITY => Entry.new(
          id: CheckRules::RULE_WRONG_ARITY,
          summary: "Call's positional argument count is outside the declared overloads' envelope.",
          fires_when: [
            "Call is `receiver.method(args...)` with explicit receiver + plain positional args.",
            "Receiver class is RBS-known and the method has a definition.",
            "Actual positional count is below the min or above the max across all overloads."
          ],
          does_not_fire_when: [
            "Call uses `*splat`, keyword arguments, block-pass, or forwarded arguments.",
            "Method declares required keyword arguments (caller must pass kwargs the rule doesn't model).",
            "Method has a `*rest` positional parameter (max arity is unbounded)."
          ],
          suppression: "`# rigor:disable call.wrong-arity`.",
          severity_authored: :error,
          severity_by_profile: { lenient: :error, balanced: :error, strict: :error },
          evidence_tier: :high,
          since: "0.0.1"
        ),

        CheckRules::RULE_BLOCK_NOT_ACCEPTED => Entry.new(
          id: CheckRules::RULE_BLOCK_NOT_ACCEPTED,
          summary: "Call passes a block to a method whose `def` declares `&nil` (Ruby 4.1: no block accepted).",
          fires_when: [
            "Call is `receiver.method { ... }`, `do ... end`, `&:symbol` or `&-> { }` with an explicit receiver.",
            "The method is a project `def` whose parameter list ends in `&nil`, and no signature declares it.",
            "Every definition of the name the receiver can reach declares `&nil`."
          ],
          does_not_fire_when: [
            "The block-pass may be nil (`&blk`, `&nil`, any other expression).",
            "A real RBS signature declares the method.",
            "The name has several definitions that disagree, an `alias` / `define_method` / `attr_*` " \
            "contribution, a project subclass that redefines it, or a refinement in effect.",
            "The receiver local's own object defines the name (`def w.m`, `class << w`, `define_singleton_method`).",
            "A plain positional call whose count is outside the envelope of a `def` without required keywords: " \
            "that is `call.wrong-arity`'s error.",
            "A `method_missing` hook, a dynamic surface or an unknown mixin sits on the receiver's chain.",
            "The call has no explicit receiver."
          ],
          suppression: "`# rigor:disable call.block-not-accepted`.",
          severity_authored: :error,
          severity_by_profile: { lenient: :error, balanced: :error, strict: :error },
          evidence_tier: :high,
          since: "0.5.2"
        ),

        CheckRules::RULE_ARGUMENT_TYPE => Entry.new(
          id: CheckRules::RULE_ARGUMENT_TYPE,
          summary: "Call passes an argument whose type the parameter cannot accept.",
          fires_when: [
            "The parameter type rejects the argument under `accepts(arg, mode: :gradual)`.",
            "Single-overload: no overload accepts the arg class (ADR-64 non-nil channel).",
            "Multi-overload: every overload rejects a pure-`nil` arg (ADR-64 nil channel) " \
            "or every overload rejects a single concrete non-nil arg class (non-nil channel).",
            "Both sides have a non-Dynamic concrete type."
          ],
          does_not_fire_when: [
            "Either the parameter or the argument is `Dynamic[T]`.",
            "The call is a coerce-dispatch operator (`+`, `-`, `*`, `/`, `<`, `>`, …) — " \
            "excluded because the `coerce` protocol makes acceptance undecidable.",
            "Method has `*rest_positionals`, required keywords, or trailing positionals.",
            "The argument type is a union (not a single concrete class)."
          ],
          suppression: "`# rigor:disable call.argument-type-mismatch`.",
          severity_authored: :error,
          severity_by_profile: { lenient: :warning, balanced: :error, strict: :error },
          evidence_tier: :high,
          since: "0.0.2"
        ),

        CheckRules::RULE_NIL_RECEIVER => Entry.new(
          id: CheckRules::RULE_NIL_RECEIVER,
          summary: "Receiver may be nil and the method is not defined on NilClass.",
          fires_when: [
            "Receiver type is `Type::Union` containing `Constant<nil>` (or `nil` from the RBS Optional).",
            "The non-nil branch has the method, but `NilClass` does not.",
            "Call is not safe-navigation (`x&.method`)."
          ],
          does_not_fire_when: [
            "Method exists on every member of the union (including NilClass).",
            "Receiver was narrowed via `return if x.nil?` / similar early-return guard.",
            "Call uses safe-navigation (`x&.method`)."
          ],
          suppression: "`# rigor:disable call.possible-nil-receiver`.",
          severity_authored: :error,
          severity_by_profile: { lenient: :warning, balanced: :error, strict: :error },
          evidence_tier: :high,
          since: "0.0.2"
        ),

        CheckRules::RULE_RAISE_NON_EXCEPTION => Entry.new(
          id: CheckRules::RULE_RAISE_NON_EXCEPTION,
          summary: "`raise` / `fail` operand provably cannot be raised (TypeError at runtime).",
          fires_when: [
            "The call is an implicit-self `raise x` / `fail x` (Kernel#raise) with a plain first " \
            "positional argument.",
            "The argument's inferred type is concrete and provably NOT a legal raise operand: not an " \
            "Exception class, not an Exception instance, not a String, and its class defines no " \
            "`#exception` (e.g. `raise 42`, `raise :sym`, `raise [1, 2]`, `raise nil` — an explicit " \
            "nil argument is a TypeError, unlike bare `raise`).",
            "A Class-object operand fires only when the class is RBS-known and its ancestry provably " \
            "excludes Exception (including a concretely-resolved bare Module).",
            "A union argument fires only when EVERY arm is independently illegal."
          ],
          does_not_fire_when: [
            "The argument is `Dynamic[T]` / untyped / unresolved, or a union with any legal or unknown arm.",
            "The call has an explicit receiver (`obj.raise(...)` is a user method, not Kernel#raise).",
            "The project redefines `raise` / `fail` anywhere the call could resolve (toplevel def, " \
            "Object/Kernel monkey-patch, or a def on the enclosing class — in source or `pre_eval:`).",
            "The argument's class defines `#exception` (RBS-declared or project-defined) — the duck " \
            "protocol `raise` consults at runtime.",
            "The instance operand's nominal class subsumes exceptions (`Object`, `Class`, `Module`, a " \
            "module type) — the runtime value may still be a legal operand.",
            "The operand's class is declared in the analyzed source — a project `sig/` that omits the " \
            "superclass would misread the ancestry as non-Exception, so source-declared classes stay silent.",
            "Bare `raise` (re-raises `$!`), or a splat / keyword / forwarded first argument."
          ],
          suppression: "`# rigor:disable call.raise-non-exception`.",
          severity_authored: :error,
          severity_by_profile: { lenient: :warning, balanced: :error, strict: :error },
          evidence_tier: :high,
          since: "0.3.0"
        ),

        CheckRules::RULE_DUMP_TYPE => Entry.new(
          id: CheckRules::RULE_DUMP_TYPE,
          summary: "`dump_type(expr)` from Rigor::Testing — informational type print.",
          fires_when: [
            "Top-level / DSL-block call to `dump_type(expr)` after `include Rigor::Testing`."
          ],
          does_not_fire_when: [
            "Outside a context that includes Rigor::Testing.",
            "Argument is not a single expression."
          ],
          suppression: "Remove the `dump_type` call (it's a debug helper, not a real diagnostic).",
          severity_authored: :info,
          severity_by_profile: { lenient: :info, balanced: :info, strict: :error },
          # Informational helper, not a correctness finding — no
          # confidence tier applies.
          evidence_tier: nil,
          since: "0.0.1"
        ),

        CheckRules::RULE_ASSERT_TYPE => Entry.new(
          id: CheckRules::RULE_ASSERT_TYPE,
          summary: "`assert_type(\"<expected>\", expr)` from Rigor::Testing — type-equality check.",
          fires_when: [
            "Inferred type's display does not match the asserted string.",
            "Useful in fixture self-assertions (every `spec/integration/fixtures/*.rb` uses it)."
          ],
          does_not_fire_when: [
            "Inferred type matches the assertion exactly."
          ],
          suppression: "Update the assertion to the actual inferred type, or correct the source.",
          severity_authored: :error,
          severity_by_profile: { lenient: :error, balanced: :error, strict: :error },
          evidence_tier: :high,
          since: "0.0.1"
        ),

        CheckRules::RULE_DEPRECATED_RUBY2_KEYWORDS => Entry.new(
          id: CheckRules::RULE_DEPRECATED_RUBY2_KEYWORDS,
          summary: "A call to the ruby2_keywords family Ruby 4.1 deprecates, under an explicit target_ruby >= 4.1.",
          fires_when: [
            "`.rigor.yml` sets `target_ruby` explicitly to \"4.1\" or later.",
            "The call reaches `Module#ruby2_keywords` (no receiver or `self` in a class / module body, a " \
            "`class << self` body or a singleton method), top-level `ruby2_keywords` (at the top level, outside " \
            "any block), or `Proc#ruby2_keywords` (a receiver typed `Proc`): removed in Ruby 4.4.",
            "The call reaches `Hash.ruby2_keywords_hash?` or `Hash.ruby2_keywords_hash` (on `Hash` or a subclass " \
            "RBS knows): removed in Ruby 4.5.",
            "The same names through `send` / `__send__` with a literal Symbol."
          ],
          does_not_fire_when: [
            "`target_ruby` is absent, is the default, is below 4.1, or is \"latest\" (which names a parser, " \
            "not a runtime).",
            "A project or `pre_eval:` file defines a method by the same name anywhere.",
            "The call sits in a block at the top level, in an `instance_eval` / `instance_exec` block, in an " \
            "instance method of a class or module, or on an explicit receiver that is not `Proc` / `Hash`.",
            "The call sits in a version-guard arm that cannot run on the stated Ruby, under a guard on " \
            "`RUBY_VERSION` that cannot be decided, or after a guard that returns or raises."
          ],
          suppression: "`# rigor:disable call.deprecated-ruby2-keywords` on the call line. To fix it instead, " \
                       "rewrite the delegation the flag serves to `(...)` or `(*args, **kwargs, &block)` first, then " \
                       "drop the `ruby2_keywords` call: removing it alone breaks keyword pass-through.",
          severity_authored: :warning,
          severity_by_profile: { lenient: :info, balanced: :warning, strict: :error },
          # Each call names a known core method on a receiver whose class the syntax or the scope fixes, and a
          # project definition of the name silences it. A file loaded only on an older Ruby is the residual.
          evidence_tier: :high,
          since: "0.4.2"
        ),

        CheckRules::RULE_DEPRECATED_STRING_CRYPT => Entry.new(
          id: CheckRules::RULE_DEPRECATED_STRING_CRYPT,
          summary: "A call to String#crypt (deprecated in Ruby 4.1), under target_ruby >= 4.1.",
          fires_when: [
            "`.rigor.yml` sets `target_ruby` explicitly to \"4.1\" or later.",
            "The call reaches `String#crypt` on a `String` receiver (literal, `String`, RBS-known subclass, " \
            "`String` refinement, or all-`String` union) or `self` in a `String` instance context (removed in 4.2).",
            "The same name through `send` / `__send__` / `public_send` with a literal Symbol."
          ],
          does_not_fire_when: [
            "`target_ruby` is absent, default, below 4.1, or \"latest\" (which names a parser, not a runtime).",
            "A project or `pre_eval:` file defines a `crypt` method anywhere.",
            "The receiver is `Dynamic`, non-`String`, a partial-`String` union (`String?`, `String | Custom`), " \
            "a class object (`class << self` / `def self.`), or `self` in `instance_eval` / `instance_exec`.",
            "The call sits in a dead or undecided `RUBY_VERSION` guard arm, or after a jumping `RUBY_VERSION` guard."
          ],
          suppression: "`# rigor:disable call.deprecated-string-crypt` on the call line, or migrate to " \
                       "`bcrypt`, `argon2`, or the `string-crypt` gem.",
          severity_authored: :warning,
          severity_by_profile: { lenient: :info, balanced: :warning, strict: :error },
          evidence_tier: :high,
          since: "0.5.2"
        ),

        CheckRules::RULE_ALWAYS_RAISES => Entry.new(
          id: CheckRules::RULE_ALWAYS_RAISES,
          summary: "Call provably raises (today: Integer division-by-zero).",
          fires_when: [
            "Receiver is `Integer` / `IntegerRange` / `Constant<Integer>`.",
            "Operator is `/` / `%` / `div` / `modulo` / `divmod`.",
            "Argument is a `Constant<Integer>` whose value is exactly zero."
          ],
          does_not_fire_when: [
            "Receiver is Float / Rational (those return Infinity / NaN, not an exception).",
            "Argument is a Union containing zero (\"may raise\" not \"always raises\")."
          ],
          suppression: "`# rigor:disable flow.always-raises`.",
          severity_authored: :error,
          severity_by_profile: { lenient: :warning, balanced: :error, strict: :error },
          evidence_tier: :high,
          since: "0.0.3"
        ),

        CheckRules::RULE_UNREACHABLE_BRANCH => Entry.new(
          id: CheckRules::RULE_UNREACHABLE_BRANCH,
          summary: "An if / unless / ternary's literal predicate makes one branch dead.",
          fires_when: [
            "Predicate is a syntactic literal: `true` / `false` / `nil` / Integer / Float / String / Symbol / Regexp.",
            "The corresponding dead branch carries a non-empty body."
          ],
          does_not_fire_when: [
            "Predicate is an inferred-constant expression (not a literal). The literal-only envelope avoids " \
            "false positives from Rigor's incomplete loop / mutation / RBS-strictness modelling.",
            "The dead branch is empty (no useful location to point at)."
          ],
          suppression: "`# rigor:disable unreachable-branch` on the dead-branch line (the diagnostic " \
                       "points at the dead branch, not the predicate, so the suppression goes there).",
          severity_authored: :warning,
          severity_by_profile: { lenient: :info, balanced: :warning, strict: :error },
          # The literal-only firing envelope makes the deadness provable from syntax alone — no inference
          # uncertainty.
          evidence_tier: :high,
          since: "0.1.2"
        ),

        CheckRules::RULE_ALWAYS_TRUTHY_CONDITION => Entry.new(
          id: CheckRules::RULE_ALWAYS_TRUTHY_CONDITION,
          summary: "An if / unless / ternary predicate's inferred type folds to a constant.",
          fires_when: [
            "Predicate's inferred type is `Type::Constant<true | false | nil | ...>`.",
            "Predicate is NOT a syntactic literal (the literal-only `flow.unreachable-branch` rule covers those)."
          ],
          does_not_fire_when: [
            "Predicate sits inside a `WhileNode` / `UntilNode` / `ForNode` / `BlockNode` / `LambdaNode` ancestor — " \
            "Rigor's mutation tracking through loop bodies is incomplete enough that an inferred " \
            "`Constant<bool>` can be a false positive.",
            "Predicate is a defensive `.nil?` / `.empty?` / `.zero?` / `.any?` / `.none?` / `.all?` / " \
            "`.respond_to?` call, also inside parentheses or under `!` / `not` — these typically fire when " \
            "the user is being more cautious than the RBS strict-on-returns sig admits.",
            "Predicate folds to a non-Constant type (Union / Nominal / Dynamic / etc.)."
          ],
          suppression: "`# rigor:disable always-truthy-condition` on the predicate line.",
          severity_authored: :warning,
          severity_by_profile: { lenient: :info, balanced: :warning, strict: :error },
          # Rests on inferred-constant folding, which inherits the loop / mutation FP envelope the
          # `does_not_fire_when` guards narrow — true positive in the common case, but not
          # literal-provable like `unreachable-branch`.
          evidence_tier: :medium,
          since: "0.1.2"
        ),

        CheckRules::RULE_UNREACHABLE_CLAUSE => Entry.new(
          id: CheckRules::RULE_UNREACHABLE_CLAUSE,
          summary: "A `case` / `when` clause the flow engine's narrowing proves can never match.",
          fires_when: [
            "The subject is a `case <local>` (`LocalVariableReadNode`), the only shape the engine narrows.",
            "Every `when` condition is a class / module constant (`when String` / `when MyClass`).",
            "The clause's narrowed body subject is `Type::Bot` — disjoint from the subject (`when String` " \
            "over an `Integer`) or already exhausted by an earlier clause (prior-exhaustion)."
          ],
          does_not_fire_when: [
            "The subject's type at case entry is `Dynamic` (disjointness is never provable under gradual " \
            "`Dynamic`, preserving the gradual guarantee) or already `Bot` (dead code, not a clause error).",
            "A `when` condition is not a class / module constant — `when nil`, ranges, regexps, and " \
            "arbitrary expressions are out of the WD1 scope.",
            "The clause sits inside a `WhileNode` / `UntilNode` / `ForNode` / `BlockNode` / " \
            "`LambdaNode` (mutation tracking through those is incomplete), or its body is empty (no useful location)."
          ],
          suppression: "`# rigor:disable unreachable-clause` on the dead-clause body line.",
          severity_authored: :warning,
          # ADR-47 WD4: balanced stays :info (one notch below its `flow.*` siblings' :warning) until the
          # regression-corpus FP gate is green.
          severity_by_profile: { lenient: :info, balanced: :info, strict: :warning },
          # Narrowing-driven proof that inherits the `always-truthy` FP envelope; balanced keeps it `:info`
          # pending the corpus gate.
          evidence_tier: :medium,
          since: "0.1.17"
        ),

        CheckRules::RULE_RETURN_IN_ENSURE => Entry.new(
          id: CheckRules::RULE_RETURN_IN_ENSURE,
          summary: "Explicit `return` inside an `ensure` clause swallows in-flight exceptions.",
          fires_when: [
            "An explicit `return` sits lexically inside the `ensure` clause of a `begin` / `def` / class " \
            "body (`ensure` always runs, so its `return` overrides the method's in-flight return value " \
            "AND silently discards any exception being raised).",
            "The `return` is inside a plain block (`each do ... return ... end`) within the ensure body — " \
            "a `return` there still exits the enclosing method."
          ],
          does_not_fire_when: [
            "The `return` is inside a nested `def`, a lambda (`->` / `lambda`), or a method-defining " \
            "block (`define_method` / `define_singleton_method` with any receiver) within the ensure " \
            "body, or the block of `send` / `__send__` / `public_send` naming one by a literal — it " \
            "exits that inner frame, not the one the `ensure` guards.",
            "The `ensure` body contains no explicit `return` (implicit last-expression values in `ensure` " \
            "are discarded harmlessly and do not swallow exceptions)."
          ],
          suppression: "`# rigor:disable flow.return-in-ensure` on the `return` line.",
          severity_authored: :warning,
          severity_by_profile: { lenient: :info, balanced: :warning, strict: :error },
          # Purely syntactic proof with a frame-aware envelope — Ruby's `ensure` semantics make every
          # firing a real control-flow hazard (RuboCop `Lint/EnsureReturn` precedent, low-FP).
          evidence_tier: :high,
          since: "0.3.0"
        ),

        CheckRules::RULE_SHADOWED_RESCUE_CLAUSE => Entry.new(
          id: CheckRules::RULE_SHADOWED_RESCUE_CLAUSE,
          summary: "A `rescue` clause an earlier clause of the same chain already fully catches.",
          fires_when: [
            "An earlier `rescue` clause in the same `begin` / `def` rescue chain names a superclass (or " \
            "the same class) of EVERY exception class the later clause names — `rescue StandardError` " \
            "followed by `rescue ArgumentError` leaves the ArgumentError arm dead.",
            "A bare `rescue` / `rescue => e` counts as the implicit `StandardError` on either side.",
            "Every exception reference in both clauses is a constant path resolving (against its lexical " \
            "namespace) to a CLASS with known ancestry — RBS / registry core classes, or a project class " \
            "whose `class Foo < Bar` superclass chain is discovered.",
            "A multi-class arm (`rescue A, B`) fires only when every class it names is covered by earlier " \
            "clauses."
          ],
          does_not_fire_when: [
            "Any exception reference in either clause is an unresolved constant, a dynamic expression " \
            "(`rescue klass_var`), or a splat (`rescue *ERRORS`) — the comparisons involving that clause " \
            "stay silent.",
            "A resolved constant is a MODULE (the `rescue MyGem::Error` module-tag mixin pattern — module " \
            "`===` semantics are custom), or a project constant the discovery cannot certify as a class.",
            "The later clause names a SUPERCLASS of an earlier one — the normal narrow-to-wide rescue order.",
            "The clauses belong to different (nested) `begin` nodes — only clauses of the same chain compare."
          ],
          suppression: "`# rigor:disable shadowed-rescue-clause` on the shadowed `rescue` line.",
          severity_authored: :warning,
          severity_by_profile: { lenient: :info, balanced: :warning, strict: :error },
          # Purely syntactic + class-ancestry proof: both sides must resolve to concrete classes with known
          # ancestry before a comparison happens, so a firing has no flow / mutation FP envelope.
          evidence_tier: :high,
          since: "0.3.0"
        ),

        CheckRules::RULE_DEAD_ASSIGNMENT => Entry.new(
          id: CheckRules::RULE_DEAD_ASSIGNMENT,
          summary: "Local variable assigned in a method body but never read.",
          fires_when: [
            "Plain `LocalVariableWriteNode` (not `+=` / `||=` / multi-assign) inside a `DefNode` body.",
            "The target name does not appear as a `LocalVariableReadNode` anywhere in the same body, " \
            "including nested blocks / lambdas.",
            "The write is not the last statement of the body (Ruby's implicit return)."
          ],
          does_not_fire_when: [
            "Top-level / class-body assignments (their reachability spans the file's introspection / require surface).",
            "The target name starts with `_` (Ruby convention for intentionally-unused).",
            "The write is a destructure (`a, b = foo`) or operator-write (`x += 1` / `x ||= 1`).",
            "The write is the last statement of the method body (assignments return their rvalue)."
          ],
          suppression: "`# rigor:disable dead-assignment` on the offending line, or rename the local to `_<name>`.",
          severity_authored: :warning,
          severity_by_profile: { lenient: :info, balanced: :warning, strict: :error },
          # The unread-write proof is reliable, but it flags a code smell rather than a runtime fault, and
          # the syntactic write classification has narrow corners (the `does_not_fire_when` exclusions).
          evidence_tier: :medium,
          since: "0.1.2"
        ),

        CheckRules::RULE_DUPLICATE_HASH_KEY => Entry.new(
          id: CheckRules::RULE_DUPLICATE_HASH_KEY,
          summary: "Duplicate literal key within a single Hash literal (the last entry wins silently at runtime).",
          fires_when: [
            "Two entries of one Hash literal — braced (`{ a: 1, a: 2 }`) or bare keyword arguments " \
            "(`m(a: 1, a: 2)`) — carry the same value-pinned literal key: a symbol (the `key:` shorthand " \
            "and `:key =>` spell the same symbol), a plain non-interpolated string, an integer, a float, " \
            "or `true` / `false` / `nil`.",
            "A `**splat` between two identical literal keys does not rescue the pair — the later literal " \
            "entry still overwrites the earlier one regardless of what the splat contributes."
          ],
          does_not_fire_when: [
            "Either key is not value-pinned at parse time: interpolated strings / symbols, constants, " \
            "method calls, locals, and `**splat` entries are never compared.",
            "The keys live in different literal kinds — `:a` vs `\"a\"`, and `1` vs `1.0` (`1.eql?(1.0)` " \
            "is false, so Hash treats them as distinct keys) never collide.",
            "The repeated keys sit in different Hash literals (nested literals are each their own scope)."
          ],
          suppression: "`# rigor:disable duplicate-hash-key` on the later occurrence's line.",
          severity_authored: :warning,
          severity_by_profile: { lenient: :info, balanced: :warning, strict: :error },
          # Purely syntactic value-pinned comparison with no metaprogramming escape: when it fires, the
          # runtime overwrite is certain (Ruby itself warns under `-w`).
          evidence_tier: :high,
          since: "0.3.0"
        ),

        CheckRules::RULE_RETURN_TYPE => Entry.new(
          id: CheckRules::RULE_RETURN_TYPE,
          summary: "Method body's last-expression type is incompatible with the declared return type.",
          fires_when: [
            "Method has a `def` body the engine can re-type.",
            "Method's RBS sig declares a non-`untyped` return type.",
            "Body's inferred return type does not flow into the declared type under gradual acceptance.",
            "When the RBS sig carries `%a{rigor:v1:return: <refinement>}` (v0.1.2), the refinement " \
            "carrier — `non-empty-string`, `positive-int`, etc. — replaces the bare RBS class for the " \
            "comparison, so a body the bare class would accept may still fail the refinement."
          ],
          does_not_fire_when: [
            "Method's declared return is `untyped` / `void`.",
            "Body's last expression is `Dynamic[T]` (the engine cannot rule out the declared type)."
          ],
          suppression: "`# rigor:disable def.return-type-mismatch`.",
          severity_authored: :warning,
          severity_by_profile: { lenient: :warning, balanced: :warning, strict: :error },
          # Depends on re-typing the body against an authored RBS return; RBS strict-on-returns plus
          # incomplete body inference makes a firing usually-right but not concrete-call certain.
          evidence_tier: :medium,
          since: "0.1.0"
        ),

        CheckRules::RULE_VISIBILITY_MISMATCH => Entry.new(
          id: CheckRules::RULE_VISIBILITY_MISMATCH,
          summary: "Explicit-receiver call to a method declared `private` in source.",
          fires_when: [
            "Call is `receiver.method(...)` with explicit non-self receiver.",
            "Receiver type resolves to `Type::Nominal[X]`, or to the class object `singleton(X)`.",
            "X is a user-defined class whose source carries the method under `private`; for a class object, " \
            "the singleton method the call reaches is private (`private_class_method`, `class << self` with " \
            "`private`, or a private method of a module X extends)."
          ],
          does_not_fire_when: [
            "Implicit-self call (no receiver) — always allowed for private.",
            "Receiver is `self` (Ruby 2.7+ permits `self.private_method`).",
            "Receiver class is RBS-known but not user-source-defined (RBS-side visibility is deferred).",
            "Method is `:protected` (subclass tracking is deferred).",
            "A `method_missing` or `respond_to_missing?` on the receiver's chain, on the side the call reaches, " \
            "may answer the call (Ruby sends a private call to `method_missing`).",
            "The visibility rests on a statement that may not run, or on files that disagree about it.",
            "On a class object: the receiver is not a constant (`self.class.x` may be a subclass that " \
            "re-publicises the name), or the call is not inside a `def` (load-time code may run before the " \
            "method is made private)."
          ],
          suppression: "`# rigor:disable method-visibility-mismatch`.",
          severity_authored: :error,
          severity_by_profile: { lenient: :warning, balanced: :error, strict: :error },
          evidence_tier: :high,
          since: "0.1.2"
        ),

        CheckRules::RULE_OVERRIDE_VISIBILITY_REDUCED => Entry.new(
          id: CheckRules::RULE_OVERRIDE_VISIBILITY_REDUCED,
          summary: "Instance-method override reduces the visibility it inherits from an ancestor.",
          fires_when: [
            "An instance `def` shadows a same-name instance method defined by a project-discovered " \
            "ancestor (included/prepended module or superclass, cross-file).",
            "The override's source-discovered visibility is strictly more restrictive than the " \
            "ancestor's (public → protected/private, or protected → private).",
            "Both visibilities are statically observable from project source."
          ],
          does_not_fire_when: [
            "Override raises or preserves visibility (only reductions break substitutability).",
            "The method is one Ruby makes private wherever it is defined (`initialize`, " \
            "`initialize_copy` / `_dup` / `_clone`, `respond_to_missing?`), so its section is not its " \
            "runtime visibility (ADR-35 WD10).",
            "The shadowed method lives on an RBS-known / third-party ancestor (RBS models only " \
            "public/private; RBS-parent visibility is a deferred follow-on).",
            "`def self.foo` singleton methods (visibility is instance-side only).",
            "The `private def foo; end` wrap-around form (not yet tracked by the visibility walker)."
          ],
          suppression: "`# rigor:disable def.override-visibility-reduced` on the override.",
          severity_authored: :warning,
          severity_by_profile: { lenient: :off, balanced: :warning, strict: :error },
          # Both the override and the shadowed ancestor visibility are statically observed from project
          # source — the substitutability violation is concrete.
          evidence_tier: :high,
          since: "0.1.15"
        ),

        CheckRules::RULE_OVERRIDE_RETURN_WIDENED => Entry.new(
          id: CheckRules::RULE_OVERRIDE_RETURN_WIDENED,
          summary: "Instance-method override widens the return type it inherits from an ancestor.",
          fires_when: [
            "An instance `def` with an authored RBS signature overrides a same-name method whose " \
            "RBS signature is declared by a project-discovered ancestor (module or superclass).",
            "The override's declared return is not acceptable where the ancestor's declared return " \
            "is expected (`parent_return.accepts(override_return)` is `:no`) — a covariance violation."
          ],
          does_not_fire_when: [
            "Either side lacks an authored RBS signature (WD1 both-sides-authored gate).",
            "The override narrows or preserves the return (covariant-safe).",
            "`initialize` and the `initialize_copy` / `_dup` / `_clone` hooks: `Class#new` / `dup` / " \
            "`clone` reach them on the receiver's own class and discard their return, outside " \
            "substitutability (ADR-35 WD10).",
            "The ancestor's return is `untyped` / `self` / an unbound generic (degrades to " \
            "`Dynamic[Top]`, which accepts everything — FP-safe).",
            "The subtype relationship between the two return types is not resolvable from loaded " \
            "Ruby classes / their ancestors (a user-only class hierarchy degrades to `:maybe` and " \
            "stays silent — the check has reach over core / stdlib / loadable-gem hierarchies).",
            "`def self.foo` singleton methods (instance-side only in v1).",
            "The shadowed method lives only on an RBS-known / third-party ancestor not in the " \
            "project-discovered chain (user-source ancestor scope in v1)."
          ],
          suppression: "`# rigor:disable def.override-return-widened` on the override.",
          severity_authored: :warning,
          severity_by_profile: { lenient: :off, balanced: :warning, strict: :error },
          # Gated on both-sides-authored RBS and a resolvable subtype relationship, so a firing is a
          # concrete covariance violation.
          evidence_tier: :high,
          since: "0.1.15"
        ),

        CheckRules::RULE_OVERRIDE_PARAM_NARROWED => Entry.new(
          id: CheckRules::RULE_OVERRIDE_PARAM_NARROWED,
          summary: "Instance-method override narrows a parameter type it inherits from an ancestor.",
          fires_when: [
            "An instance `def` with an authored RBS signature overrides a same-name method whose " \
            "RBS signature is declared by a project-discovered ancestor (module or superclass).",
            "At some matching positional parameter index, the override's slot cannot accept the " \
            "ancestor's parameter type (`override_param.accepts(parent_param)` is `:no`) — a " \
            "contravariance violation (the override narrowed the parameter)."
          ],
          does_not_fire_when: [
            "Either side lacks an authored RBS signature (WD1 both-sides-authored gate).",
            "The override widens or preserves the parameter (contravariant-safe).",
            "`initialize` and the `initialize_copy` / `_dup` / `_clone` hooks: `Class#new` / `dup` / " \
            "`clone` reach them only on the receiver's own class, so no parent-typed caller passes the " \
            "parent's arguments (ADR-35 WD10).",
            "Either side is overloaded (more than one method type — arm mapping is ambiguous).",
            "The ancestor's parameter is `untyped` / an unbound generic / an interface (degrades " \
            "to `Dynamic[Top]`, which is passable to anything — FP-safe).",
            "The subtype relationship between the two parameter types is not resolvable from loaded " \
            "Ruby classes / their ancestors (a user-only class hierarchy degrades to `:maybe` and " \
            "stays silent — the check has reach over core / stdlib / loadable-gem hierarchies).",
            "Arity / keyword-requiredness divergence (out of scope for v1 — positional types only).",
            "`def self.foo` singleton methods (instance-side only in v1).",
            "The shadowed method lives only on an RBS-known / third-party ancestor (user-source " \
            "ancestor scope in v1)."
          ],
          suppression: "`# rigor:disable def.override-param-narrowed` on the override.",
          severity_authored: :warning,
          severity_by_profile: { lenient: :off, balanced: :warning, strict: :error },
          # Gated on both-sides-authored RBS and a resolvable subtype relationship, so a firing is a
          # concrete contravariance violation.
          evidence_tier: :high,
          since: "0.1.15"
        ),

        CheckRules::RULE_IVAR_WRITE_MISMATCH => Entry.new(
          id: CheckRules::RULE_IVAR_WRITE_MISMATCH,
          summary: "Same instance variable assigned a different concrete class within one class.",
          fires_when: [
            "Two or more `@var = ...` writes occur in instance methods of the same class.",
            "First write's rvalue resolves to a concrete class (Nominal / Singleton / Constant / Tuple → " \
            "\"Array\" / HashShape → \"Hash\").",
            "A later write's rvalue resolves to a different concrete class."
          ],
          does_not_fire_when: [
            "Later write is `nil` — the `@cache = nil` clear-idiom is allowlisted.",
            "The class's RBS declares the ivar (`@var: T`, or the slot an `attr_*` member implies, own or " \
            "inherited) and that type accepts both the first write and the later one.",
            "Either side is Union / Dynamic / IntegerRange / a shape-varied carrier.",
            "Writes live in different classes that happen to share an ivar name.",
            "Writes are in a singleton body — `def self.foo` or a `class << self` def — those track " \
            "separately.",
            "Writes are in a `def` inside an anonymous-class factory block (`Class.new do … end`, " \
            "`Module.new`, `Struct.new`, `Data.define`): that body defines another class.",
            "The class descends from a plugin-declared per-invocation class (ADR-125; rigor-actionpack declares " \
            "`ActionController::Base` / `ActionController::API`, rigor-actionmailer `ActionMailer::Base`), and the " \
            "write and every conflicting write sit in different actions: public methods no callback macro or " \
            "`helper_method` names. One action runs per instance."
          ],
          suppression: "`# rigor:disable ivar-write-mismatch` on the offending write.",
          severity_authored: :error,
          severity_by_profile: { lenient: :warning, balanced: :warning, strict: :error },
          # Both writes resolve to concrete classes before firing; the union / Dynamic / clear-idiom
          # escapes are excluded.
          evidence_tier: :high,
          since: "0.1.2"
        ),

        CheckRules::RULE_GLOBAL_WRITE_TYPE_MISMATCH => Entry.new(
          id: CheckRules::RULE_GLOBAL_WRITE_TYPE_MISMATCH,
          summary: "A special global is assigned a literal its setter rejects (TypeError at runtime).",
          fires_when: [
            "The write is `$g = literal` to a special whose setter checks the value: `$/` / `$-0`, `$,` and " \
            "`$\\` (a String or nil), `$;` / `$-F` (a String, a Regexp, nil, or an object with `to_str`), `$~` " \
            "(a MatchData or nil), `$0` / `$PROGRAM_NAME` (a String or an object with `to_str`), `$.` (an " \
            "Integer, a Float, or an object with `to_int`), `$-i` (a String, nil, false, or an object with " \
            "`to_str`), and `$stdout` / `$>` / `$stderr` (an object that responds to `write`, ADR-117 WD2).",
            "The value is a literal node — an Integer, Float, Rational or imaginary literal, a String, Symbol " \
            "or Regexp literal (interpolated or not), an Array or Hash literal, or `nil` / `true` / `false`, " \
            "parenthesised or not — whose class the setter does not take: `$/ = 1`, `$/ = /x/`, `$~ = \"x\"`, " \
            "`$0 = nil`, `$. = \"3\"`, `$stdout = 1`.",
            "Where the setter also converts (`to_str`, `to_int`) or asks for `write`, the literal's object " \
            "cannot answer that method: RBS gives its class neither the method nor a `method_missing` / " \
            "`respond_to_missing?` / `respond_to?` of its own, and the program defines none of them anywhere.",
            "The envelope is the interpreter's setter, not the global's RBS declaration: `$/ = /x/` fires " \
            "although `$;` takes a Regexp."
          ],
          does_not_fire_when: [
            "The special's setter accepts every value: `$stdin` (never checked, ADR-117 WD2), `$_`, `$VERBOSE`, " \
            "`$DEBUG`, `$=`; nor `$@`, whose setter depends on whether `$!` is set.",
            "The value is not a literal — a variable, a method call, a constant, a conditional — whatever its " \
            "inferred type: a class RBS declares without `write` or `to_str` does not prove the object lacks it.",
            "RBS gives the literal's class the method or a hatch of its own (a `sig/` reopening or `include` " \
            "counts).",
            "The program — any project or `pre_eval:` file — defines the method or a `method_missing` / " \
            "`respond_to_missing?` / `respond_to?` anywhere, in any spelling (`def`, `define_method`, " \
            "`define_singleton_method`, `alias`, `alias_method`, `attr_*`, a delegation macro, a string `eval`, " \
            "the same through `send`) and on any receiver, or defines a method whose name no literal spells (a " \
            "computed `define_method` or `send` name, a string `eval` whose code is not a plain literal, a name " \
            "whose bytes are not valid in its encoding). " \
            "This is blanket: no census of where a definition lands can be complete, so the literal of every " \
            "class declines, whatever the definition's owner.",
            "An ancestor's surface is rewritten from outside (`Integer.include(M)`, `Object.include(M)`, a string " \
            "`class_eval`), or a top-level `include` / `prepend` / `extend`, or an ancestor's `include`, names a " \
            "module RBS does not rule out.",
            "For `$stdout` / `$>` / `$stderr`, a refinement that may add `write`, to any class, and a `using` in " \
            "effect at the write. Which class it refines is not followed. The `to_str` / `to_int` conversions, and a " \
            "refined `respond_to_missing?` / `respond_to?`, ignore refinements, so those still fire.",
            "Any project or `pre_eval:` file aliases the special (`alias $stdout $out`, on either side).",
            "The write is `$g op= v`, `$g ||= v`, `$g &&= v`, a multiple-assignment target, a `for` index, or a " \
            "`rescue => $g` reference: their value is not type-checked.",
            "The write sits in the dead arm of a decidable version guard. Other code that never runs (`if " \
            "false`, after `return`) is not recognised, and a write there still fires."
          ],
          suppression: "`# rigor:disable global.write-type-mismatch` on the write.",
          severity_authored: :error,
          severity_by_profile: { lenient: :warning, balanced: :error, strict: :error },
          # A literal's class is exact, the setter's envelope is the running interpreter's, and every way a program can
          # give the object the method the setter asks for declines; the write then raises every time it runs.
          evidence_tier: :high,
          since: "0.4.0"
        ),

        CheckRules::RULE_GLOBAL_READONLY_WRITE => Entry.new(
          id: CheckRules::RULE_GLOBAL_READONLY_WRITE,
          summary: "A read-only special global is written (NameError at runtime).",
          fires_when: [
            "The write is `$g = value`, `$g op= value`, or a target of a multiple assignment (`$g, x = ...`, " \
            "`*$g`) — forms that always write — to a special Ruby defines read-only: `$!`, `$$`, `$?`, `$<`, " \
            "`$FILENAME`, `$*`, `$:` / `$LOAD_PATH` / `$-I`, `$\"` / `$LOADED_FEATURES`, `$-W`, `$-p`, `$-l`, " \
            "`$-a`.",
            "Whatever the value: the setter raises `NameError` (`$! is a read-only variable`) before it " \
            "looks at it."
          ],
          does_not_fire_when: [
            "The write is `$g ||= v` or `$g &&= v`, which writes only when the current value is falsy " \
            "(truthy): `$LOAD_PATH ||= []` never writes.",
            "The write is a `for` index or a `rescue => $g` reference.",
            "Any project or `pre_eval:` file aliases the special (`alias $! $err`, on either side), which can " \
            "make the name another variable.",
            "Mutating the value is not a write: `$LOAD_PATH << dir` and `$LOADED_FEATURES.delete(f)` stay silent.",
            "The write sits in the dead arm of a decidable version guard. Other code that never runs is not " \
            "recognised, and a write there still fires."
          ],
          suppression: "`# rigor:disable global.readonly-write` on the write.",
          severity_authored: :error,
          severity_by_profile: { lenient: :error, balanced: :error, strict: :error },
          # Syntactic: the name alone decides it, and the write raises every time it runs.
          evidence_tier: :high,
          since: "0.4.0"
        ),

        CheckRules::RULE_SUPPRESSION_UNKNOWN_RULE => Entry.new(
          id: CheckRules::RULE_SUPPRESSION_UNKNOWN_RULE,
          summary: "A `# rigor:disable[-file]` comment names a rule that does not exist.",
          fires_when: [
            "A `# rigor:disable` / `# rigor:disable-file` marker carries a token that is not a canonical " \
            "rule id, a legacy alias, `all`, or a family wildcard (`call` / `flow` / ...).",
            "The token is also not a known non-catalogue engine diagnostic (`rbs_extended.*`, `dynamic.*`, " \
            "`rbs.*`, `pre-eval.*`, or a bare engine id such as `load-error`).",
            "Typically a typo — `call.undefined-metod` — leaving the suppression silently ineffective."
          ],
          does_not_fire_when: [
            "The token resolves (canonical id, legacy alias, `all`, family wildcard, known engine id).",
            "The token starts with `plugin.` — plugins load dynamically, so their rule vocabulary cannot " \
            "be enumerated statically and under-warning is the FP-safe direction.",
            "The marker does not open the comment (documentation prose quoting the syntax, a doubled " \
            "`##` comment, or an `=begin` block) — that is not parsed as a suppression either.",
            "The comment merely mentions the marker followed by non-token text (documentation prose " \
            "like \"`# rigor:disable <rule>` comments\") — that is not parsed as a suppression either."
          ],
          suppression: "Fix or remove the dead token; `# rigor:disable suppression.unknown-rule` on the " \
                       "same line, or `disable: [\"suppression.unknown-rule\"]` in `.rigor.yml`.",
          severity_authored: :warning,
          severity_by_profile: { lenient: :warning, balanced: :warning, strict: :warning },
          # Pure token-table membership over the same tables the suppression matcher uses — no inference
          # uncertainty; the plugin/prose escapes above are excluded before firing.
          evidence_tier: :high,
          since: "0.3.0"
        ),

        CheckRules::RULE_SUPPRESSION_EMPTY => Entry.new(
          id: CheckRules::RULE_SUPPRESSION_EMPTY,
          summary: "A `# rigor:disable[-file]` comment lists no rules.",
          fires_when: [
            "A comment is exactly the bare marker (`# rigor:disable` / `# rigor:disable-file`) with " \
            "nothing but whitespace or commas after it.",
            "Such a marker suppresses nothing — the author almost certainly meant to name rules or `all`."
          ],
          does_not_fire_when: [
            "At least one token follows the marker (each token is then checked by " \
            "`suppression.unknown-rule` instead).",
            "The marker does not open the comment (documentation prose quoting the syntax).",
            "Non-token text follows the marker (documentation prose mentioning the syntax)."
          ],
          suppression: "Complete the marker (`# rigor:disable <rule>` / `all`) or delete it; " \
                       "`disable: [\"suppression.empty\"]` in `.rigor.yml`.",
          severity_authored: :warning,
          severity_by_profile: { lenient: :warning, balanced: :warning, strict: :warning },
          # Syntactic: the marker word is present and the token list is provably empty.
          evidence_tier: :high,
          since: "0.3.0"
        ),

        CheckRules::RULE_SUPPRESSION_UNUSED => Entry.new(
          id: CheckRules::RULE_SUPPRESSION_UNUSED,
          summary: "A `# rigor:disable[-file]` comment, or one rule in it, suppressed nothing in this run.",
          fires_when: [
            "A `# rigor:disable` marker names a rule that reported nothing on the marker's line, or a " \
            "`# rigor:disable-file` marker names one that reported nothing anywhere in the file.",
            "When every rule in the marker is idle the comment is reported once; otherwise each idle rule " \
            "is reported at its own column and the rules that did suppress something are not."
          ],
          does_not_fire_when: [
            "The rule cannot report in this run: it is in `disable:`, resolved `:off` by the severity " \
            "profile, `severity_overrides:` or `bleeding_edge:`, or (`call.deprecated-ruby2-keywords`, " \
            "`call.deprecated-string-crypt`) not run for the stated `target_ruby`.",
            "The token is `all`, `pre-eval`, any `plugin.`-prefixed id, or a non-catalogue engine id, or a " \
            "family with a member that cannot be judged per file: the `effect.*` and " \
            "`rbs.contradicting-signature` rows (produced after per-file analysis), " \
            "`call.self-undefined-method` (recorded only without a worker pool) and `suppression.unused` " \
            "itself. An unknown token is `suppression.unknown-rule`'s.",
            "The file was not analysed (a parse error, a crash) or the marker sits in a dead version-guard arm.",
            "The marker matched a row that a later step dropped (a dead version-guard arm, deduplication, " \
            "the severity profile, the baseline): matching happens where the marker is applied."
          ],
          suppression: "Delete the idle rule or marker. Only a marker naming `suppression.unused` itself " \
                       "(on the line, or `# rigor:disable-file suppression.unused`) or `disable:` silences " \
                       "it; `all` and the `suppression` family do not.",
          severity_authored: :info,
          severity_by_profile: { lenient: :info, balanced: :info, strict: :warning },
          # A pure comparison of the marker against the rows the same pass produced, restricted to the rules
          # whose every row that pass sees.
          evidence_tier: :high,
          since: "0.4.9"
        ),

        CheckRules::RULE_VALUE_USE_VOID => Entry.new(
          id: CheckRules::RULE_VALUE_USE_VOID,
          summary: "A value recovered from an author-declared `-> void` return is used in value context.",
          fires_when: [
            "A call resolves through direct RBS dispatch (the receiver's own resolvable class) to a method " \
            "whose selected overload declares a `-> void` return.",
            "That call node sits in a value position: an assignment right-hand side (`x = obj.log(...)`), a " \
            "call's explicit receiver (`obj.log(...).inspect`), or a call's positional argument.",
            "The `use-of-void-value` bleeding-edge feature is enabled (the rule resolves `:off` otherwise)."
          ],
          does_not_fire_when: [
            "The void call is a bare statement (statement context) — a `void` result is accepted there.",
            "The value is a legitimate `top` (an author-declared `-> top` return) or any non-void type — " \
            "only an author-declared `-> void` is recorded, so a real `top` never fires.",
            "The `-> void` return was resolved through the Object / user-class ancestor fallback rather than " \
            "direct dispatch (the transitive / ancestor case is deferred, ADR-100 WD4).",
            "The `use-of-void-value` bleeding-edge feature is not enabled (the default)."
          ],
          suppression: "`# rigor:disable static.value-use.void` on the call line, or " \
                       "`disable: [\"static.value-use.void\"]` in `.rigor.yml`.",
          severity_authored: :warning,
          severity_by_profile: { lenient: :off, balanced: :off, strict: :off },
          # Recorded only for an author-written `-> void` on the direct-dispatch path — the strongest
          # possible "do not rely on this return" signal — so a firing is a concrete misuse, not an
          # inference guess. It ships `:off` behind `bleeding_edge:` per ADR-50 WD1 (a new required
          # diagnostic is a compatibility change), not for lack of confidence.
          evidence_tier: :high,
          since: "0.3.0"
        ),

        CheckRules::RULE_EFFECT_ENVELOPE_EXCEEDED => Entry.new(
          id: CheckRules::RULE_EFFECT_ENVELOPE_EXCEEDED,
          summary: "A method performs an effect its declared envelope does not admit.",
          fires_when: [
            "Effect collection is on — the default since v0.5.0, off only with a written " \
            "`effects: false` — and `effects.check` is on (it defaults to on whenever " \
            "collection is).",
            "The method's RBS carries an envelope — `%a{pure}` (the empty bound) or " \
            "`%a{rigor:v1:effect <labels>}` — written on the method, or on its class / module and " \
            "distributed to it.",
            "The method's PROVEN effect labels — its own body plus the transitive closure over the " \
            "project methods it calls — include a label no member of the bound subsumes."
          ],
          does_not_fire_when: [
            "A written `effects: false` turns collection off, or `effects.check: false` is set — " \
            "an annotation alone never turns the check on.",
            "The method only mutates what its own frame allocated and never let escape: that carries " \
            "no label at all, so no envelope, `%a{pure}` included, can be exceeded by it.",
            "The label is only suspected rather than proven — an unresolved or dynamic call taints " \
            "the summary's exhaustiveness bit and contributes nothing to the proven lane, so " \
            "\"possibly more\" never produces a finding.",
            "The envelope names a label the effect registry does not recognise (a typo, a retired " \
            "spelling): the whole tag then reads as unbounded, which suppresses findings rather " \
            "than inventing them.",
            "The envelope was written on a supertype rather than on this class — the inherited-bound " \
            "(Liskov) reading is `effect.liskov-widened`.",
            "The envelope was written outside the project's own `signature_paths:` RBS (core, a " \
            "gem's shipped RBS): only project-authored envelopes are checked. Such an envelope is " \
            "still imported as a `≤` bound at calls INTO it, which produces no finding."
          ],
          suppression: "`# rigor:disable effect.envelope-exceeded` on the Ruby `def` line (the " \
                       "diagnostic is positioned there, not on the `.rbs` line), or " \
                       "`disable: [\"effect.envelope-exceeded\"]` in `.rigor.yml`. Widening or " \
                       "removing the envelope is the real fix.",
          severity_authored: :warning,
          severity_by_profile: { lenient: :warning, balanced: :warning, strict: :error },
          # FP-safe by two accepted constructions at once: opt-in by author directive (the envelope IS
          # the directive, so a firing is never unsolicited — the `conforms-to` construction) and
          # as-strict-as-proven (the proven lane only; taint never fires). What it costs to be wrong is
          # bounded by the author having asked the question.
          evidence_tier: :high,
          since: "0.3.4"
        ),

        CheckRules::RULE_EFFECT_LISKOV_WIDENED => Entry.new(
          id: CheckRules::RULE_EFFECT_LISKOV_WIDENED,
          summary: "An override performs or declares an effect the envelope it inherits does not admit.",
          fires_when: [
            "Effect collection is on — the default since v0.5.0, off only with a written " \
            "`effects: false` — and `effects.check` is on (it defaults to on whenever " \
            "collection is).",
            "A method the project defines redefines a method of a SUPERCLASS, and that ancestor's " \
            "definition carries an envelope — written on it, distributed from its class, or put " \
            "there by an `effects.envelopes:` convention. The nearest enveloped ancestor wins.",
            "The override declares NO envelope of its own and its PROVEN effect labels — its body " \
            "plus the transitive closure over the project methods it calls — include a label the " \
            "inherited bound does not admit.",
            "Or the override declares its OWN envelope and that bound is wider than the inherited " \
            "one. This half is proven-independent: two authored bounds, compared by subsumption."
          ],
          does_not_fire_when: [
            "A written `effects: false` turns collection off, or `effects.check: false` is set.",
            "Nobody wrote an envelope on the overridden method. The check is both-sides-authored: " \
            "an override alone can never produce it.",
            "The override is purer than the bound it inherits — that is the whole point of an upper " \
            "bound, and a narrower envelope on an override is correct by construction.",
            "The relation is a module include rather than a subclass. An includer's own `def` sits " \
            "AHEAD of the module's in Ruby's ancestry rather than under it, so the substitutability " \
            "argument that licenses this check does not apply.",
            "The override only mutates what its own frame allocated (no label), or the label is only " \
            "suspected rather than " \
            "proven: an unresolved or dynamic call taints exhaustiveness and contributes nothing to " \
            "the proven lane.",
            "The ancestor's envelope names a label the registry does not recognise: the whole tag " \
            "reads as unbounded, which suppresses findings rather than inventing them."
          ],
          suppression: "`# rigor:disable effect.liskov-widened` on the override's Ruby `def` line, or " \
                       "`disable: [\"effect.liskov-widened\"]` in `.rigor.yml`. Widening the " \
                       "ancestor's envelope — or moving the effect out of the override — is the real " \
                       "fix.",
          severity_authored: :warning,
          severity_by_profile: { lenient: :warning, balanced: :warning, strict: :error },
          # Both-sides-authored in the ADR-35 sense — an envelope on the ancestor is the directive, and
          # the override is a `def` the project wrote — and as strict as proven on the half that reads a
          # body at all. The other half compares two authored bounds and reads nothing inferred.
          evidence_tier: :high,
          since: "0.3.4"
        ),

        CheckRules::RULE_EFFECT_UNKNOWN_LABEL => Entry.new(
          id: CheckRules::RULE_EFFECT_UNKNOWN_LABEL,
          summary: "An effect declaration names a label the registry does not recognise, so it " \
                   "bounds nothing.",
          fires_when: [
            "Effect collection is on — the default since v0.5.0, off only with a written " \
            "`effects: false` — and `effects.check` is on: the same gate as " \
            "`effect.envelope-exceeded`. The diagnostic that says an envelope stopped " \
            "enforcing fires only where envelopes are enforced.",
            "A `%a{rigor:v1:effect <labels>}` envelope — in `.rbs`, or written as an rbs-inline " \
            "`# @rbs %a{…}` comment — names a token the effect registry does not know after plugin " \
            "load, which makes the WHOLE tag read as unbounded (⊤), or an `effects.tolerated:` " \
            "entry names one, which then tolerates nothing.",
            "Label intent is evident from one of four signals: the spelling is within two edits of " \
            "a known label, another member of the same list is known, the token carries two or " \
            "more dot-separated segments, or the registry's retired table names it."
          ],
          does_not_fire_when: [
            "A written `effects: false` turns collection off, or `effects.check: false` is set.",
            "The unrecognised token is a lone far-off word (`database`): a vocabulary is open by " \
            "design, so a bare word nothing resembles is as likely to be a label this project has " \
            "not registered as it is a typo. The tag still reads ⊤ — silence here is about the " \
            "diagnostic, never about the reading.",
            "The tag is malformed rather than unrecognised (`io/db`, an empty list): a grammar " \
            "violation is a different condition, reported through the `RBS::Extended` conflict " \
            "channel.",
            "The label is registered — by the shared registry, by `effects.labels:`, or by a " \
            "plugin that owns its root."
          ],
          suppression: "`disable: [\"effect.unknown-label\"]` in `.rigor.yml`, or a baseline entry. " \
                       "A `# rigor:disable` comment works only where the diagnostic lands in a " \
                       "`.rb` file (an rbs-inline annotation); Rigor does not read suppression " \
                       "comments out of `.rbs` or `.rigor.yml`. Fixing the spelling is the real fix.",
          severity_authored: :info,
          severity_by_profile: { lenient: :info, balanced: :info, strict: :warning },
          # Syntactic and author-directed at once: the token is provably outside the vocabulary, and
          # the author wrote the declaration that names it. The intent gate is what keeps an open
          # vocabulary from turning into noise.
          evidence_tier: :high,
          since: "0.3.4"
        ),

        # ADR-103 WD15 precondition 5 / #409 — retired at v0.5.0. It answered "annotations are present and no
        # `effects:` block enables anything that reads them"; once an absent block means collection on, the only
        # way to be off is writing `effects: false`, a deliberate answer of the kind this rule always stayed quiet
        # for. The id stays catalogued so an existing `disable:` entry, severity override or suppression comment
        # naming it keeps resolving instead of turning into an unknown-rule finding on upgrade.
        CheckRules::RULE_EFFECT_ANNOTATIONS_UNCHECKED => Entry.new(
          id: CheckRules::RULE_EFFECT_ANNOTATIONS_UNCHECKED,
          summary: "Retired in 0.5.0: effect collection is on by default, so effect annotations are checked " \
                   "unless `.rigor.yml` writes `effects: false` or `effects: {check: false}`.",
          fires_when: [
            "Never, since 0.5.0. Before it, it fired once per run when the project's own signatures carried a " \
            "`%a{pure}` or `%a{rigor:v1:effect …}` annotation and `.rigor.yml` carried no `effects:` block."
          ],
          does_not_fire_when: [
            "Any configuration, since 0.5.0. With no `effects:` key collection runs and `effect.envelope-exceeded` " \
            "checks the annotations; `effects: false` and `effects: {check: false}` are deliberate opt-outs."
          ],
          suppression: "Nothing to suppress. An existing `disable:` entry or `# rigor:disable` token naming the id " \
                       "still resolves and can be removed.",
          severity_authored: :info,
          severity_by_profile: { lenient: :info, balanced: :info, strict: :info },
          evidence_tier: nil,
          since: "0.3.4"
        ),

        CheckRules::RULE_CONTRADICTING_SIGNATURE => Entry.new(
          id: CheckRules::RULE_CONTRADICTING_SIGNATURE,
          summary: "Two declarations of one method provably contradict: no value or call satisfies both.",
          fires_when: [
            "A method is declared both in the project's `sig/` and by an inline `# @rbs` / `#:` " \
            "annotation, and the return or a parameter every call must pass holds two proven-disjoint " \
            "types — distinct literals, a literal outside such a class, or two classes written absolutely " \
            "whose RBS comes from Ruby core or the stdlib, neither an RBS ancestor of the other " \
            "(`::String` against `::Integer`) — or the two keyword-free declarations accept " \
            "positional counts that cannot meet, or one requires a keyword the other cannot take in any " \
            "form. Several overloads are paired by correspondence, never by order. Positioned at the " \
            "`.rbs` member; Rigor reads that declaration.",
            "A member-level `%a{rigor:v1:return: …}` or `%a{rigor:v1:param: …}` refinement is proven " \
            "disjoint from the type its own member declares, in every overload it applies to " \
            "(`rigor:v1:return: positive-int` on `-> String`)."
          ],
          does_not_fire_when: [
            "One declaration refines the other (`String` against `non-empty-string`, `Symbol` against " \
            "`:asc | :desc`, `bool` against `TrueClass`): the two merge to the more precise one, silently.",
            "Either side is `untyped`, `void` or `top` in that position — consistent with everything.",
            "Rigor cannot prove the two contradict: a module or interface on either side, a class the " \
            "project declares (in `sig/`, inline or only in Ruby), a gem's class, any relative class name, " \
            "two element types of one generic class, a type alias, `self`, a type variable, a proc, an " \
            "optional or rest position, any block position, overloads that do not pair one to one, or " \
            "differently shaped parameter lists that still overlap. The " \
            "inline signature is then dropped and reported as `source-rbs-annotation-not-honoured` (info).",
            "A refinement is written on one overload rather than on the member: call sites do not honour it.",
            "Two `.rbs` files declare the same method (that fails the class's definition build, " \
            "`rbs.coverage.definition-build-failed`), or a project `.rbs` collides with bundled RBS " \
            "(the file is quarantined, `rbs.coverage.quarantined-signature`)."
          ],
          suppression: "`disable: [\"rbs.contradicting-signature\"]` in `.rigor.yml`, or a baseline entry. A " \
                       "`# rigor:disable` comment does not reach a row positioned in a `.rbs` file. The real " \
                       "fix is to regenerate the stale signature or correct the annotation.",
          severity_authored: :error,
          severity_by_profile: { lenient: :error, balanced: :error, strict: :error },
          # Both sides are authored declarations, and a firing needs a proof that no value or call satisfies
          # both — the ADR-35 both-sides-authored construction, with every doubt routed to the `:info` row.
          evidence_tier: :high,
          since: "0.4.0"
        ),

        CheckRules::RULE_PLUGIN_API_SURFACE => Entry.new(
          id: CheckRules::RULE_PLUGIN_API_SURFACE,
          summary: "Plugin code calls a member a `Rigor::Plugin` interface does not declare.",
          fires_when: [
            "The call's receiver is typed by a `Rigor::Plugin` interface (`_Scope`, `_Environment`, " \
            "`_Services`, `_FactStore`, `_Configuration`), possibly with `nil`: a hook's `scope`, " \
            "`scope.environment`, `services.fact_store`, and so on.",
            "The interface does not declare the called method, and neither does `Object` (with `Kernel` and " \
            "`BasicObject`).",
            "The call sits inside a class whose superclass chain reaches `Rigor::Plugin::Base`.",
            "The `plugin-api-surface` bleeding-edge feature is enabled, or a `severity_overrides:` key names " \
            "`plugin.api-surface` (the rule resolves `:off` otherwise; a dot-free `plugin` key does not reach it)."
          ],
          does_not_fire_when: [
            "The interface declares the method (`scope.type_of(node)`), or every object answers it " \
            "(`scope.nil?`, `scope.respond_to?(...)`). A call that a `respond_to?` guard protects still fires.",
            "The value lost its interface type: a join with an untyped value, a helper parameter with no " \
            "signature, or the result of a `&.` call on a value that may be nil. It reads as `untyped` there.",
            "The call is outside a `Rigor::Plugin::Base` subclass, or inside `Rigor::Plugin::Base` itself.",
            "The `plugin-api-surface` bleeding-edge feature is not enabled (the default)."
          ],
          suppression: "`# rigor:disable plugin.api-surface` on the call line, or " \
                       "`disable: [\"plugin.api-surface\"]` in `.rigor.yml`. The fix is to call a member the " \
                       "interface declares or a public namespace (`Rigor::Reflection`, ...).",
          severity_authored: :warning,
          severity_by_profile: { lenient: :off, balanced: :off, strict: :off },
          # The receiver's interface type comes from Rigor's own signatures and the member list is the
          # interface's declaration, so a firing is a call outside the declared surface. It ships `:off`
          # behind `bleeding_edge:` because it is a new discipline (ADR-50 Decision 3), not for lack of
          # confidence.
          evidence_tier: :high,
          since: "0.4.8"
        ),

        CheckRules::RULE_SUPPRESSION_UNKNOWN_MARKER => Entry.new(
          id: CheckRules::RULE_SUPPRESSION_UNKNOWN_MARKER,
          summary: "A comment uses a suppression marker Rigor does not recognise " \
                   "(`rigor:disable-next-line`, `rigor:enable`, ...).",
          fires_when: [
            "A comment OPENS with `rigor:disable-<suffix>` for a suffix other than `file`, or with " \
            "`rigor:enable[-<suffix>]` — typically the RuboCop reflex `# rigor:disable-next-line " \
            "<rule>` — followed by nothing or a rule-list-shaped remainder.",
            "Such a marker is invisible to the whole suppression grammar, so it silently suppresses " \
            "nothing; Rigor's only markers are `# rigor:disable <rules>` (same line) and " \
            "`# rigor:disable-file <rules>`."
          ],
          does_not_fire_when: [
            "The marker is one of the two recognised forms (their tokens are then checked by " \
            "`suppression.unknown-rule` / `suppression.empty` instead).",
            "The marker does not open the comment (documentation prose quoting the spelling).",
            "Non-token text follows the marker (documentation prose mentioning the spelling)."
          ],
          suppression: "Rewrite as `# rigor:disable <rules>` on the offending line (Rigor has no " \
                       "next-line or enable form) or delete the comment; " \
                       "`disable: [\"suppression.unknown-marker\"]` in `.rigor.yml`.",
          severity_authored: :warning,
          severity_by_profile: { lenient: :warning, balanced: :warning, strict: :warning },
          # Syntactic: the marker word is present and provably outside the suppression grammar; the
          # prose escape is excluded before firing.
          evidence_tier: :high,
          since: "0.3.0"
        )
      }.freeze
      Ractor.make_shareable(ENTRIES)

      module_function

      # Looks up a rule by canonical id, legacy alias, or family wildcard. Returns the matching entries:
      #
      # - canonical id → 1-element array,
      # - legacy alias → 1-element array (resolved to canonical),
      # - family token (`call`) → every entry under that family,
      # - unknown token → empty array.
      def resolve(token)
        token = token.to_s
        return [ENTRIES.fetch(token)] if ENTRIES.key?(token)

        if CheckRules::LEGACY_RULE_ALIASES.key?(token)
          canonical = CheckRules::LEGACY_RULE_ALIASES.fetch(token)
          return [ENTRIES.fetch(canonical)]
        end

        if CheckRules::RULE_FAMILIES.include?(token)
          return ENTRIES.values.select { |entry| entry.id.start_with?("#{token}.") }.sort_by(&:id)
        end

        []
      end

      def all
        ENTRIES.values.sort_by(&:id)
      end

      # Rigor's confidence tier (`:high` / `:medium` / `:low`) that a firing of `token` is a true positive,
      # or nil for an informational rule (`dump.type`) or an unknown / non-built-in token (plugin and
      # `rbs_extended.*` rules carry no built-in tier). Resolves legacy aliases. See {Entry}'s
      # `evidence_tier` documentation for the tier semantics.
      def evidence_tier(token)
        entries = resolve(token)
        return nil unless entries.size == 1

        entries.first.evidence_tier
      end

      # Stable documentation URL for `token`, or nil for an unknown / non-built-in token. The URL is the
      # published diagnostics catalogue page anchored at the rule's per-rule anchor
      # (`#rule-<id-with-dots-as-dashes>`); the page itself names `rigor explain <rule>` as the
      # authoritative per-rule reference. Resolves legacy aliases to the canonical id.
      def documentation_url(token)
        entries = resolve(token)
        return nil unless entries.size == 1

        "#{DOCUMENTATION_BASE}##{doc_anchor(entries.first.id)}"
      end

      # The per-rule fragment a `documentation_url` points at: `call.undefined-method` →
      # `rule-call-undefined-method`. The `04-diagnostics.md` catalogue carries the matching `<a id>`
      # anchors.
      def doc_anchor(rule_id)
        "rule-#{rule_id.tr('.', '-')}"
      end
    end
  end
end
