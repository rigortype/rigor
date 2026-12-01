# frozen_string_literal: true

module Rigor
  module LanguageServer
    # Issue #2726 — the editor-presentation settings a client sends under its `rigor` section, in
    # `initialize`'s `initializationOptions` and in `workspace/didChangeConfiguration`'s `settings`.
    #
    # Only presentation is configurable here, never analysis semantics: the same file gets the same diagnostics
    # in every editor and `rigor check` stays the truth. So nothing here reaches the analysis configuration or a
    # cache key; the publisher filters what it sends and nothing else.
    #
    # Accepted keys (`docs/internal-spec/language-server.md` § "Editor settings"):
    #
    # - `diagnostics.minimumSeverity` — `"error"`, `"warning"`, `"info"` or `"hint"` (the default: show all).
    # - `inlayHints` — a map of hint kind to Boolean. Carried and stored only; #2727 defines the kinds and
    #   their consumer, so a kind name nobody reads yet is kept, not reported.
    #
    # A key outside the allowlist, or a value of the wrong type, is ignored and logged, never applied and never
    # an error response. Ignored means the current value stands.
    class EditorSettings
      # Ordered from most to least severe; the index + 1 is the LSP `DiagnosticSeverity` integer.
      SEVERITIES = %w[error warning info hint].freeze
      DEFAULT_MINIMUM_SEVERITY = "hint"

      attr_reader :minimum_severity, :inlay_hints

      def initialize(minimum_severity: DEFAULT_MINIMUM_SEVERITY, inlay_hints: {})
        @minimum_severity = minimum_severity
        @inlay_hints = inlay_hints.dup.freeze
        freeze
      end

      DEFAULT = new

      # @param raw — the `initializationOptions` value, or the `settings` value of a `didChangeConfiguration`.
      #   Accepted as `{ rigor: { ... } }` (what the VS Code extension sends, and what `settings = { rigor = ... }`
      #   gives in Neovim) or as the bare section. A section replaces the current settings whole, so `{}` and
      #   `{ rigor: {} }` give the defaults; `nil` and `{ rigor: nil }` carry no section and give `current`.
      # @param current — the settings in force, which stand wherever the payload is ignored: a payload or section
      #   that is not an object keeps all of them, and an invalid value keeps that key's current value.
      # @param log — receives one line per ignored key or value.
      def self.parse(raw, log:, current: DEFAULT)
        return current if raw.nil?
        return reject(log, "settings", raw, current) unless raw.is_a?(Hash)

        section = raw.key?(:rigor) ? raw[:rigor] : raw
        return current if section.nil?
        return reject(log, "rigor", section, current) unless section.is_a?(Hash)

        Parser.new(log, current).parse(section)
      end

      def self.reject(log, key, value, current)
        log.call("ignoring editor setting `#{key}`: expected an object, got #{value.inspect}")
        current
      end
      private_class_method :reject

      # The one place the project's switches meet the editor's (#2726 § Precedence): the project may switch an
      # editor feature off and the editor cannot switch it back on. An editor may still switch off what the
      # project leaves on.
      #
      # @param project — `{ inlay_hints: { "kind" => Boolean } }`. No `.rigor.yml` key feeds it yet (#2727 adds
      #   one), so the server passes `{}` today.
      def self.effective(editor, project: {})
        hints = editor.inlay_hints.dup
        project.fetch(:inlay_hints, {}).each { |kind, enabled| hints[kind] = false if enabled == false }
        new(minimum_severity: editor.minimum_severity, inlay_hints: hints)
      end

      # The LSP `DiagnosticSeverity` integer at or below which a diagnostic is published (1 = Error … 4 = Hint).
      def severity_threshold = SEVERITIES.index(minimum_severity) + 1

      # Reads the `rigor` section, logging what it drops; a dropped value leaves the current one standing.
      class Parser
        KEYS = %i[diagnostics inlayHints].freeze
        DIAGNOSTICS_KEYS = %i[minimumSeverity].freeze

        def initialize(log, current)
          @log = log
          @current = current
        end

        def parse(section)
          unknown(section, KEYS, "")
          EditorSettings.new(
            minimum_severity: minimum_severity(section[:diagnostics]),
            inlay_hints: inlay_hints(section[:inlayHints])
          )
        end

        private

        def minimum_severity(diagnostics)
          return DEFAULT_MINIMUM_SEVERITY if diagnostics.nil?
          unless diagnostics.is_a?(Hash)
            return ignore("diagnostics", diagnostics, "an object",
                          @current.minimum_severity)
          end

          unknown(diagnostics, DIAGNOSTICS_KEYS, "diagnostics.")
          value = diagnostics.fetch(:minimumSeverity, DEFAULT_MINIMUM_SEVERITY)
          return value if SEVERITIES.include?(value)

          ignore("diagnostics.minimumSeverity", value, "one of #{SEVERITIES.join(', ')}", @current.minimum_severity)
        end

        def inlay_hints(hints)
          return {} if hints.nil?
          return ignore("inlayHints", hints, "an object", @current.inlay_hints) unless hints.is_a?(Hash)

          hints.each_with_object({}) do |(kind, enabled), acc|
            name = kind.to_s
            if [true, false].include?(enabled)
              acc[name] = enabled
            else
              ignore("inlayHints.#{kind}", enabled, "true or false", nil)
              acc[name] = @current.inlay_hints[name] if @current.inlay_hints.key?(name)
            end
          end
        end

        def unknown(hash, allowed, prefix)
          (hash.keys - allowed).each { |key| @log.call("ignoring unknown editor setting `#{prefix}#{key}`") }
        end

        # Logs the dropped value and returns the value that stands in for it.
        def ignore(key, value, expected, standing)
          @log.call("ignoring editor setting `#{key}`: expected #{expected}, got #{value.inspect}")
          standing
        end
      end
    end
  end
end
