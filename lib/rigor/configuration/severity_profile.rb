# frozen_string_literal: true

module Rigor
  class Configuration
    # ADR-8 § "Severity profile" — three named profiles tune the severity of every built-in
    # `Analysis::CheckRules` rule for the run. Profiles are applied as a **final filter** on
    # `Diagnostic#severity`: rules emit with their authored severity, then `Analysis::Runner` re-stamps the
    # severity from the active profile before adding the diagnostic to the result.
    #
    # Three profiles:
    #
    # - `lenient`: Only proven (`:no`) diagnostics are errors; uncertain (`:maybe`) drop to `:warning`.
    #   Useful for incremental adoption on legacy code.
    # - `balanced` (**default**): Current Rigor stance — most rules `:error`; `dump.type` `:info`; uncertain
    #   rules `:warning`.
    # - `strict`: Rules report at `:error`, except the few the table below deliberately holds lower
    #   (`flow.unreachable-clause`, `effect.unknown-label`, the suppression rules, `:off` opt-ins). CI-friendly.
    #
    # The resolution order, first match wins:
    #
    # 1. An explicit `severity_overrides:` entry for the row (`resolve`'s `overrides:`).
    # 2. A bleeding-edge severity override.
    # 3. The profile's entry for the canonical rule id.
    # 4. The diagnostic's own authored severity (the rule's default); an unrecognised rule keeps it.
    module SeverityProfile
      VALID_PROFILES = %i[lenient balanced strict].freeze
      VALID_SEVERITIES = %i[error warning info off].freeze

      DEFAULT_PROFILE = :balanced

      # Per-profile severity tables. Missing keys fall back to the diagnostic's authored severity (typically
      # `:error`).
      PROFILES = {
        lenient: {
          "call.undefined-method" => :error,
          "call.self-undefined-method" => :off,
          "call.unresolved-toplevel" => :off,
          "call.wrong-arity" => :error,
          "call.block-not-accepted" => :error,
          "call.argument-type-mismatch" => :warning,
          "call.possible-nil-receiver" => :warning,
          "call.raise-non-exception" => :warning,
          # Issue #1692 — the code runs on the stated Ruby (it warns, and breaks only at the removal version), so the
          # rule takes the slot of the rules that report working-but-wrong code: `flow.unreachable-branch`'s
          # info / warning / error. It runs only under an explicit `target_ruby` of 4.1 or later.
          "call.deprecated-ruby2-keywords" => :info,
          "call.deprecated-string-crypt" => :info,
          "flow.always-raises" => :warning,
          "flow.unreachable-branch" => :info,
          "flow.dead-assignment" => :info,
          "flow.always-truthy-condition" => :info,
          "flow.unreachable-clause" => :info,
          "flow.duplicate-hash-key" => :info,
          "flow.return-in-ensure" => :info,
          "flow.shadowed-rescue-clause" => :info,
          "assert.type-mismatch" => :error,
          "dump.type" => :info,
          "def.return-type-mismatch" => :warning,
          "def.method-visibility-mismatch" => :warning,
          "def.override-visibility-reduced" => :off,
          "def.override-return-widened" => :off,
          "def.override-param-narrowed" => :off,
          "def.ivar-write-mismatch" => :warning,
          # Issue #1367 — both report a write its setter rejects, so it raises on every run. The type check rests on
          # an inferred value type, so it follows `call.argument-type-mismatch` (warning under lenient); the
          # read-only write needs no type at all, so it is an error in every profile.
          "global.write-type-mismatch" => :warning,
          "global.readonly-write" => :error,
          # ADR-8 companion (PHPStan IgnoreParseErrorRule-modelled): a broken suppression comment is
          # equally bad in every profile — it silently fails to do what the author believes it does — so
          # both rules stay :warning across all three profiles (including strict).
          "suppression.unknown-rule" => :warning,
          "suppression.empty" => :warning,
          "suppression.unknown-marker" => :warning,
          # Issue #2545 — an idle marker is clutter, not a defect: `:info` by default, a notch up under strict.
          "suppression.unused" => :info,
          # ADR-100 — a new required diagnostic (ADR-50 WD1), so it is `:off` in every shipped profile and
          # reaches a user only through the `use-of-void-value` bleeding-edge feature, which overrides this
          # to `:warning`.
          # ADR-103 WD8 / #383 — fires only on the author's own envelope directive, so it is never
          # unsolicited noise and needs no bleeding-edge gate (collection itself is on by default since
          # v0.5.0, #409): `:warning` even under lenient, `:error` under strict.
          "effect.envelope-exceeded" => :warning,
          # ADR-103 WD14 / #386 — the inherited-bound reading rides its sibling's severities exactly:
          # both-sides-authored (someone wrote the ancestor's envelope), and as strict as proven.
          "effect.liskov-widened" => :warning,
          # ADR-103 WD14 — `unknown-label` info / info / warning. It reports that a bound stopped
          # bounding, never that code is wrong, so even `strict` stops at `:warning`.
          "effect.unknown-label" => :info,
          # The residual is advisory in every profile: it says a declaration is inert, and the fix is
          # a config edit the author may deliberately not want.
          "effect.annotations-unchecked" => :info,
          "static.value-use.void" => :off,
          "plugin.api-surface" => :off,
          # Opt-in author assertion: you only see it if you wrote a
          # `conforms-to` directive, so it stays a :warning even in
          # lenient — it is never unsolicited noise.
          "rbs_extended.unsatisfied-conformance" => :warning,
          # ADR-112 WD5 / #1075 — an error in every profile, lenient included. The rule guards its
          # false-positive rate through its narrow definition of a contradiction, and ADR-112 WD5 rules
          # out lowering the severity instead; only a proven disagreement between two declarations the
          # project wrote itself can fire.
          "rbs.contradicting-signature" => :error
        }.freeze,
        balanced: {
          "call.undefined-method" => :error,
          "call.self-undefined-method" => :off,
          "call.unresolved-toplevel" => :warning,
          "call.wrong-arity" => :error,
          "call.block-not-accepted" => :error,
          "call.argument-type-mismatch" => :error,
          "call.possible-nil-receiver" => :error,
          "call.raise-non-exception" => :error,
          "call.deprecated-ruby2-keywords" => :warning,
          "call.deprecated-string-crypt" => :warning,
          "flow.always-raises" => :error,
          "flow.unreachable-branch" => :warning,
          "flow.dead-assignment" => :warning,
          "flow.always-truthy-condition" => :warning,
          # ADR-47 WD4: stays :info (not :warning like its siblings) in the
          # default balanced profile. The 16-corpus sweep fired zero times, which is not
          # evidence for a louder default; promotion waits for a real firing to triage.
          "flow.unreachable-clause" => :info,
          "flow.duplicate-hash-key" => :warning,
          "flow.return-in-ensure" => :warning,
          "flow.shadowed-rescue-clause" => :warning,
          "assert.type-mismatch" => :error,
          "dump.type" => :info,
          "def.return-type-mismatch" => :warning,
          "def.method-visibility-mismatch" => :error,
          "def.override-visibility-reduced" => :warning,
          "def.override-return-widened" => :warning,
          "def.override-param-narrowed" => :warning,
          "def.ivar-write-mismatch" => :warning,
          "global.write-type-mismatch" => :error,
          "global.readonly-write" => :error,
          "suppression.unknown-rule" => :warning,
          "suppression.empty" => :warning,
          "suppression.unknown-marker" => :warning,
          "suppression.unused" => :info,
          "static.value-use.void" => :off,
          "plugin.api-surface" => :off,
          "effect.envelope-exceeded" => :warning,
          "effect.liskov-widened" => :warning,
          "effect.unknown-label" => :info,
          "effect.annotations-unchecked" => :info,
          "rbs_extended.unsatisfied-conformance" => :warning,
          "rbs.contradicting-signature" => :error
        }.freeze,
        strict: {
          "call.undefined-method" => :error,
          "call.self-undefined-method" => :off,
          "call.unresolved-toplevel" => :error,
          "call.wrong-arity" => :error,
          "call.block-not-accepted" => :error,
          "call.argument-type-mismatch" => :error,
          "call.possible-nil-receiver" => :error,
          "call.raise-non-exception" => :error,
          "call.deprecated-ruby2-keywords" => :error,
          "call.deprecated-string-crypt" => :error,
          "flow.always-raises" => :error,
          "flow.unreachable-branch" => :error,
          "flow.dead-assignment" => :error,
          "flow.always-truthy-condition" => :error,
          # ADR-47: strict opts into the new rule at :warning (one notch
          # below its :error siblings) while it proves out — see the
          # balanced-profile note above.
          "flow.unreachable-clause" => :warning,
          "flow.duplicate-hash-key" => :error,
          "flow.return-in-ensure" => :error,
          "flow.shadowed-rescue-clause" => :error,
          "assert.type-mismatch" => :error,
          "dump.type" => :error,
          "def.return-type-mismatch" => :error,
          "def.method-visibility-mismatch" => :error,
          "def.override-visibility-reduced" => :error,
          "def.override-return-widened" => :error,
          "def.override-param-narrowed" => :error,
          "def.ivar-write-mismatch" => :error,
          "global.write-type-mismatch" => :error,
          "global.readonly-write" => :error,
          "suppression.unknown-rule" => :warning,
          "suppression.empty" => :warning,
          "suppression.unknown-marker" => :warning,
          "suppression.unused" => :warning,
          # `:off` even under strict: the gate is `bleeding_edge:`, not the profile (ADR-50 WD1 / ADR-100).
          "static.value-use.void" => :off,
          "plugin.api-surface" => :off,
          "effect.envelope-exceeded" => :error,
          "effect.liskov-widened" => :error,
          "effect.unknown-label" => :warning,
          # `:info` even under strict: a residual that failed a build would punish the project for
          # carrying an annotation it has not opted into checking, which is the opposite of the point.
          "effect.annotations-unchecked" => :info,
          "rbs_extended.unsatisfied-conformance" => :error,
          "rbs.contradicting-signature" => :error
        }.freeze
      }.freeze

      module_function

      # Resolves the configured severity for a diagnostic given the active profile and any per-rule
      # overrides.
      #
      # @param rule — canonical rule id (`call.undefined-method`).
      # @param authored_severity — severity the rule emitted the diagnostic with (`:error`, `:warning`,
      #   `:info`).
      # @param profile — one of {VALID_PROFILES}; falls back to {DEFAULT_PROFILE} for unknown values.
      # @param overrides — per-rule severity overrides from `.rigor.yml`'s
      #   `severity_overrides:` map. Keys are canonical rule ids; values are {VALID_SEVERITIES} symbols.
      #   Family-wildcard keys (`call`) match every rule under that prefix.
      # @param bleeding_edge_overrides — the severity map imposed by the active ADR-50
      #   § WD2 bleeding-edge features ({Rigor::BleedingEdge.severity_overrides_for}). Consulted *below* the
      #   user's own `overrides` (so an explicit `severity_overrides:` entry, exact or family wildcard,
      #   always wins) and *above* the profile table. Exact rule ids only — the overlay never carries family
      #   wildcards. Empty while the overlay is unpopulated, so the default leaves resolution bit-for-bit
      #   unchanged.
      # @param qualified_rule — the row's `<source_family>.<rule>` id (`plugin_loader.load-error`); equal to `rule`
      #   for a built-in row. Issue #1985 — an override key may spell it.
      # @param plugin_family — `plugin.<id>` for a row a plugin emitted, nil for every other row. Such a row answers
      #   to an override only by its `qualified_rule` or this whole-plugin key, never by its bare `rule` or a family
      #   wildcard: plugins share bare rules (`load-error`), and a bare key would re-stamp them all.
      # @return the resolved severity. Returns `:off` to mean "drop the diagnostic entirely".
      def resolve(rule:, authored_severity:, profile: DEFAULT_PROFILE, overrides: {}, bleeding_edge_overrides: {},
                  qualified_rule: rule, plugin_family: nil)
        return authored_severity if rule.nil?

        override = row_override(rule, qualified_rule, plugin_family, overrides)
        return override.to_sym if override

        bleeding = bleeding_edge_overrides[rule]
        return bleeding.to_sym if bleeding

        profile_table = PROFILES[profile] || PROFILES.fetch(DEFAULT_PROFILE)
        profile_table.fetch(rule, authored_severity)
      end

      # Issue #1985 — the `severity_overrides:` entry a row answers to, or nil. A plugin's row: its qualified id, then
      # its `plugin.<id>`. Any other row: its qualified id (the plugin loader's
      # `plugin_loader.load-error`), then its bare rule, then a family wildcard. The qualified key is the more specific
      # one, so it wins over the bare key, as it does for a plugin's row.
      def row_override(rule, qualified_rule, plugin_family, overrides)
        return overrides[qualified_rule] || overrides[plugin_family] unless plugin_family.nil?

        overrides[qualified_rule] || overrides[rule] || family_override(rule, overrides)
      end

      private_class_method :row_override

      # Rule ids a dot-free family key does not reach. `plugin.api-surface` is the one built-in id under `plugin.`,
      # the prefix of plugin rows, so a `plugin` key must not turn the bleeding-edge rule on (#2822); `disable:
      # [plugin]` does not reach it either. A key naming the id itself still does, in either direction.
      FAMILY_FALLBACK_EXEMPT = ["plugin.api-surface"].freeze

      # A family name has no `.` in it, so only a dot-free key can match one. `resolve` runs for every
      # diagnostic in a run's stream, and most configurations carry no such key (usually no overrides at all),
      # so the split below is skipped for them rather than allocating a name that nothing can match.
      def family_override(rule, overrides)
        return nil unless overrides.any? { |key, _| !key.to_s.include?(".") }
        return nil if FAMILY_FALLBACK_EXEMPT.include?(rule)

        family = rule.split(".").first
        return nil if family.nil?

        overrides[family]
      end

      private_class_method :family_override
    end
  end
end
