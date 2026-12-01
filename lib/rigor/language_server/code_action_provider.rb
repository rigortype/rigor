# frozen_string_literal: true

require_relative "buffer_resolution"
require_relative "suppression_edits"
require_relative "signature_action"
require_relative "../analysis/check_rules"
require_relative "../analysis/rule_catalog"

module Rigor
  module LanguageServer
    # Issue #2728 — answers `textDocument/codeAction` with the actions that do not change what the program does:
    # suppress a diagnostic on its line or in its file, open a rule's documentation, and write a method's inferred
    # signature to `sig/` ({SignatureAction}). Specified in `docs/internal-spec/language-server.md` § "Code actions".
    class CodeActionProvider
      include BufferResolution

      KIND_QUICK_FIX = "quickfix"
      KIND_REWRITE = SignatureAction::KIND
      KINDS = [KIND_QUICK_FIX, KIND_REWRITE].freeze

      # `CodeActionTriggerKind.Automatic`: the client asked on its own (a cursor move, a lightbulb). The signature
      # action types the whole file on every request, which would hold the server's loop on every cursor move, so it
      # answers only a request the user made (`Invoked`, or a client that does not say).
      TRIGGER_AUTOMATIC = 2

      # The `only` kinds that ask for the signature action. A request without `only` (VS Code's quick-fix menu, Ctrl+.)
      # does not: the user there usually wants a quick fix, and would wait seconds for the signature action's typing.
      # The Refactor menu (Ctrl+Shift+R) sends `only: ["refactor"]`.
      SIGNATURE_KINDS = ["refactor", KIND_REWRITE].freeze

      # The command "open the documentation" runs. The server executes it (`workspace/executeCommand`); its name is
      # outside the VS Code extension's own `rigor.*` commands, which the client registers itself.
      OPEN_DOCUMENTATION_COMMAND = "rigor.server.openRuleDocumentation"
      COMMANDS = [OPEN_DOCUMENTATION_COMMAND].freeze

      # @param published_version — `uri -> Integer or nil`: the buffer version the diagnostics on screen for `uri`
      #   were computed from (`DiagnosticPublisher#published_version`).
      def initialize(buffer_table:, project_context:, published_version:)
        @buffer_table = buffer_table
        @project_context = project_context
        @published_version = published_version
        @signature_action = SignatureAction.new(buffer_table: buffer_table, project_context: project_context)
      end

      # @param context — the request's `CodeActionContext`: the client's diagnostics at the range, and `only`.
      # @param range — the request's `Range`, where the signature action looks for a `def`; nil offers none.
      # @param versioned_edits — whether the client applies `documentChanges`; every edit action needs a versioned
      #   edit, so a client without it gets none.
      # @param signature_client — the {SignatureAction::Client} capabilities the signature edit needs; nil offers none.
      # @return an Array of LSP `CodeAction`s.
      def provide(uri:, context:, range: nil, versioned_edits: true, signature_client: nil)
        only = context[:only]
        actions = kind_requested?(only, KIND_QUICK_FIX) ? quick_fixes(uri, context, versioned_edits) : []
        return actions unless range && signature_client && versioned_edits && signature_requested?(only)
        return actions if context[:triggerKind] == TRIGGER_AUTOMATIC

        actions + signature_actions(uri, range, signature_client)
      end

      # Whether an in-source marker reaches diagnostics of `rule` (the LSP `code`, `Diagnostic#qualified_rule`): a
      # built-in check rule, a `pre-eval.*` row, or a plugin's qualified `plugin.<id>.<rule>`. A run-level row
      # (`plugin_loader.*`, `rbs.coverage.*`, …) answers only to the `disable:` list and the baseline.
      def self.suppressible?(rule)
        Analysis::CheckRules::ALL_RULES.include?(rule) ||
          Analysis::CheckRules::PRE_EVAL_RULES.include?(rule) ||
          rule.match?(/\A#{Regexp.escape(Analysis::CheckRules::PLUGIN_FAMILY_PREFIX)}[^.]+\.[^.]+/o)
      end

      private

      def kind_requested?(only, kind)
        return true if only.nil?

        Array(only).any? { |asked| asked == "" || asked == kind || kind.start_with?("#{asked}.") }
      end

      def signature_requested?(only)
        only.is_a?(Array) && only.any? { |kind| SIGNATURE_KINDS.include?(kind) }
      end

      def quick_fixes(uri, context, versioned_edits)
        diagnostics = Array(context[:diagnostics]).select { |diagnostic| rigor_rule(diagnostic) }
        return [] if diagnostics.empty?

        suppressions(uri, diagnostics, versioned_edits) + documentation_actions(diagnostics)
      end

      # Offered on the buffer version whose diagnostics were last published, as the suppressions are.
      def signature_actions(uri, range, client)
        path, entry = buffer_for(uri)
        return [] if entry.nil? || @published_version.call(uri) != entry.version

        @signature_action.provide(path: path, entry: entry, range: range, client: client)
      end

      def rigor_rule(diagnostic)
        return nil unless diagnostic.is_a?(Hash) && diagnostic[:source] == "rigor"

        code = diagnostic[:code]
        code.is_a?(String) && !code.empty? ? code : nil
      end

      # One line action per (line, rule) and one file action per rule, each against the buffer version the
      # diagnostics came from. None when the buffer has moved on since they were published: their lines may no longer
      # be the lines they name.
      def suppressions(uri, diagnostics, versioned_edits)
        return [] unless versioned_edits

        path, entry = buffer_for(uri)
        return [] if entry.nil? || !path.end_with?(".rb")
        return [] unless @published_version.call(uri) == entry.version

        edits = SuppressionEdits.new(entry.bytes, version: target_ruby)
        suppressible = diagnostics.select { |diagnostic| self.class.suppressible?(rigor_rule(diagnostic)) }
        line_actions(suppressible, edits, uri, entry.version) + file_actions(suppressible, edits, uri, entry.version)
      end

      def line_actions(diagnostics, edits, uri, version)
        diagnostics.uniq { |diagnostic| [diagnostic.dig(:range, :start, :line), rigor_rule(diagnostic)] }
                   .filter_map do |diagnostic|
          rule = rigor_rule(diagnostic)
          line = diagnostic.dig(:range, :start, :line)
          edit = line.is_a?(Integer) && edits.line_edit(line: line, rule: rule)
          edit && edit_action("Suppress #{rule} on this line", diagnostic, uri, version, edit)
        end
      end

      def file_actions(diagnostics, edits, uri, version)
        diagnostics.uniq { |diagnostic| rigor_rule(diagnostic) }.filter_map do |diagnostic|
          rule = rigor_rule(diagnostic)
          edit = edits.file_edit(rule: rule)
          edit && edit_action("Suppress #{rule} in this file", diagnostic, uri, version, edit)
        end
      end

      def documentation_actions(diagnostics)
        diagnostics.uniq { |diagnostic| rigor_rule(diagnostic) }.filter_map do |diagnostic|
          rule = rigor_rule(diagnostic)
          next unless Analysis::RuleCatalog.documentation_url(rule)

          title = "Open the documentation for #{rule}"
          {
            title: title,
            kind: KIND_QUICK_FIX,
            diagnostics: [diagnostic],
            command: { title: title, command: OPEN_DOCUMENTATION_COMMAND, arguments: [rule] }
          }
        end
      end

      def edit_action(title, diagnostic, uri, version, edit)
        {
          title: title,
          kind: KIND_QUICK_FIX,
          diagnostics: [diagnostic],
          edit: { documentChanges: [{ textDocument: { uri: uri, version: version }, edits: [edit] }] }
        }
      end

      def target_ruby
        configuration = @project_context&.configuration
        configuration.respond_to?(:target_ruby) ? configuration.target_ruby : nil
      end
    end
  end
end
