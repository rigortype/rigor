# frozen_string_literal: true

require_relative "../diagnostic"
require_relative "rule_ids"
require_relative "suppression"

module Rigor
  module Analysis
    module CheckRules
      # Issue #2545 — `suppression.unused`: a `# rigor:disable` / `# rigor:disable-file` marker, or one rule token in
      # it, that suppressed nothing in the run that read it. {CheckRules.diagnose} calls
      # {.unused_suppression_diagnostics} with every row it produced for the file; the runner and the worker session
      # pass {.inactive_rules}. The marker grammar is {Suppression}'s.
      #
      # It is decided inside per-file analysis on purpose: the rows ride the per-file result into the worker pool's
      # reply, the run cache and an incremental recheck exactly as every other rule's do, so each run shape gives a
      # cold sequential run's answer. The price is the tokens that pass cannot vouch for, which stay silent.
      module UnusedSuppression
        module_function

        # Issue #2545 — catalogue ids a per-file pass cannot vouch for, so a token naming one is never reported unused:
        #
        # - the `effect.*` rows and `rbs.contradicting-signature` are produced after per-file analysis, by the
        #   envelope pass and the run-level aggregator, and run their own suppression there; the `effects:` block
        #   is not even part of the per-file cache identity;
        # - `effect.annotations-unchecked`, retired at v0.5.0 (#409): nothing emits it, so every marker naming it
        #   would read as unused. Its id stays known so the markers that silenced it before keep loading, and
        #   reporting them would make the retirement itself a new row on upgrade;
        # - `call.self-undefined-method`, a deliberate deferral: it was exempt because only the sequential runner
        #   recorded it, and since #3520 the worker pool records it too. Lifting the exemption means dropping the
        #   id here and pinning its `suppression.unused` answer in the run-shape spec, as #2545 did for the rest;
        # - `suppression.unused` itself, whose rows exist only after this check.
        UNUSED_UNKNOWABLE_RULES = [
          RULE_EFFECT_ENVELOPE_EXCEEDED, RULE_EFFECT_LISKOV_WIDENED, RULE_EFFECT_UNKNOWN_LABEL,
          RULE_EFFECT_ANNOTATIONS_UNCHECKED, RULE_CONTRADICTING_SIGNATURE, RULE_SELF_UNDEFINED_METHOD,
          RULE_SUPPRESSION_UNUSED
        ].to_set.freeze
        DEPRECATED_RULES = [
          RULE_DEPRECATED_RUBY2_KEYWORDS, RULE_DEPRECATED_STRING_CRYPT
        ].to_set.freeze
        private_constant :UNUSED_UNKNOWABLE_RULES, :DEPRECATED_RULES

        # Issue #2545 — the catalogue ids that cannot report in a run under `configuration`: in `disable:`, resolved
        # `:off` by the severity profile, `severity_overrides:` or the bleeding-edge overlay, or (the deprecation
        # rules) not run for the stated Ruby. Every input is in {Configuration#to_h}, so the run cache and the
        # incremental fingerprint already tell two such sets apart.
        def inactive_rules(configuration)
          disabled = CheckRules.expand_rule_tokens(configuration.disabled_rules)
          deprecations_inactive = !RubyDeprecations.active?(configuration.stated_runtime_ruby)
          ALL_RULES.select do |rule|
            CheckRules.config_disabled?(rule, disabled) || resolved_off?(rule, configuration) ||
              (deprecations_inactive && DEPRECATED_RULES.include?(rule))
          end.to_set.freeze
        end

        def resolved_off?(rule, configuration)
          Configuration::SeverityProfile.resolve(
            rule: rule, authored_severity: :warning,
            profile: configuration.severity_profile, overrides: configuration.severity_overrides,
            bleeding_edge_overrides: configuration.bleeding_edge_severity_overrides
          ) == :off
        end

        # Issue #2545 — `suppression.unused`: a marker, or one rule token in it, that matched none of `produced`
        # (every row per-file analysis made for the file before suppression, so a row deduplicated or otherwise
        # dropped later still counts). Reported only where this pass sees every row the token could match:
        #
        # - the token resolves to catalogue ids, none of them in {UNUSED_UNKNOWABLE_RULES} or in `inactive_rules`
        #   ({.inactive_rules}); `all`, a `plugin.` token, a `pre-eval` or other non-catalogue token, and a
        #   family with one such member stay silent, and an unknown token is `suppression.unknown-rule`'s;
        # - a line marker matches a row on its own line, a file marker a row anywhere in the file, and a row
        #   counts for every marker and token that covers it, so a line marker the file marker repeats is
        #   still credited.
        #
        # A marker whose every token is unused is reported once, at the comment; otherwise each unused token is
        # reported at its own column. A row is suppressed only by a marker that names `suppression.unused`
        # itself: `all` and the `suppression` family do not reach it, so an idle blanket marker cannot silence
        # its own report.
        def unused_suppression_diagnostics(path, comments, produced:, inactive_rules:)
          return [] if inactive_rules.nil? || inactive_rules.include?(RULE_SUPPRESSION_UNUSED)

          markers = comments.filter_map do |comment|
            kind, match = Suppression.match_marker(comment)
            [comment, kind, match] if kind
          end
          return [] if markers.empty?

          rows = markers.flat_map do |comment, kind, match|
            unused_marker_diagnostics(path, comment, kind, match, produced, inactive_rules)
          end
          drop_acknowledged_unused(rows, markers)
        end

        def unused_marker_diagnostics(path, comment, kind, match, produced, inactive_rules)
          tokens = token_spans(match)
          line = comment.location.start_line
          unused = tokens.select do |token, _offset|
            rules = reportable_rules(token, inactive_rules)
            rules && produced.none? { |row| rules.include?(row.rule) && (kind == :file || row.line == line) }
          end
          return [] if unused.empty?

          marker = kind == :file ? "rigor:disable-file" : "rigor:disable"
          if unused.size == tokens.size
            [unused_diagnostic(path, comment, 0, marker, kind, unused.map(&:first), whole: true)]
          else
            unused.map do |token, offset|
              unused_diagnostic(path, comment, offset, marker, kind, [token], whole: false)
            end
          end
        end

        # Each rule token of a marker with its byte offset from the comment's start.
        def token_spans(match)
          raw = match[:rules]
          base = match.begin(:rules)
          spans = []
          raw.scan(/[^\s,]+/) { spans << [Regexp.last_match[0], base + Regexp.last_match.begin(0)] }
          spans
        end

        # The catalogue ids `token` stands for when a per-file pass can say it matched nothing, else nil.
        def reportable_rules(token, inactive_rules)
          # `plugin.api-surface` is a catalogue id, but the token is also the whole-plugin token of a plugin named
          # `api-surface`, whose rows a separate filter matches. `all` resolves to nil below.
          return nil if token.start_with?(PLUGIN_FAMILY_PREFIX)

          rules = CheckRules.resolve_rule_token(token)
          return nil if rules.nil? || rules.empty?
          return nil unless rules.all? do |rule|
            ALL_RULES.include?(rule) && !UNUSED_UNKNOWABLE_RULES.include?(rule) && !inactive_rules.include?(rule)
          end

          rules
        end

        def unused_diagnostic(path, comment, offset, marker, kind, tokens, whole:)
          named = tokens.map { |token| "`#{token}`" }.join(" or ")
          scope = kind == :file ? "in this file" : "on this line"
          subject = whole ? "`# #{marker} #{tokens.join(', ')}`" : "#{named} in `# #{marker}`"
          remedy = whole ? "remove the comment" : "remove the token"
          Diagnostic.new(
            path: path,
            line: comment.location.start_line,
            column: comment.location.start_column + offset + 1,
            message: "#{subject} suppressed nothing: no #{named} diagnostic was reported #{scope} in this run, " \
                     "so #{remedy}.",
            severity: :info,
            rule: RULE_SUPPRESSION_UNUSED,
            source_family: :builtin
          )
        end

        # A `suppression.unused` row answers only to a marker naming that id exactly, on its line or file-wide.
        def drop_acknowledged_unused(rows, markers)
          return rows if rows.empty?

          file_wide = false
          lines = Set.new
          markers.each do |comment, kind, match|
            next unless Suppression.marker_tokens(match[:rules]).include?(RULE_SUPPRESSION_UNUSED)

            if kind == :file
              file_wide = true
            else
              lines << comment.location.start_line
            end
          end
          return [] if file_wide

          rows.reject { |row| lines.include?(row.line) }
        end
      end
    end
  end
end
