# frozen_string_literal: true

require_relative "../json_text"
require_relative "json_document"

module Rigor
  class CLI
    # Renderer for `rigor plugins`. Produces a human-readable text table and a JSON representation from the same row
    # shape (the Hash {Rigor::CLI::PluginsCommand#build_rows} returns).
    #
    # The two formats carry the same content; JSON is meant for tooling (SKILLs, CI, editor integrations) while text is
    # for interactive inspection. Rows are printed in the order the loader resolved them.
    class PluginsRenderer # rubocop:disable Metrics/ClassLength
      # `inflection:` (ADR-90) is nil, or `{required_by: [ids], available: Boolean}` — the activation-time
      # `Plugin::Inflector` probe result when a loaded plugin consumes the shared inflection helper.
      def initialize(rows:, configuration_path:, inflection: nil)
        @rows = rows
        @configuration_path = configuration_path
        @inflection = inflection
      end

      def text
        lines = []
        lines << header
        lines << ""
        @rows.each_with_index do |row, index|
          lines.concat(row_lines(row))
          lines << "" unless index == @rows.size - 1
        end
        lines << ""
        lines << footer
        lines.concat(inflection_warning_lines)
        lines.join("\n")
      end

      def json
        payload = {
          "configuration" => @configuration_path,
          "plugins" => @rows.map { |row| row_json(row) },
          "summary" => summary
        }
        unless @inflection.nil?
          payload["inflection"] = {
            "required_by" => @inflection.fetch(:required_by),
            "available" => @inflection.fetch(:available)
          }
        end
        JsonText.pretty(JsonDocument.stamp(payload, mode: "status"))
      end

      # ADR-37 § "Machine-readable capability catalogue" — the focused per-plugin extension-protocol dump. Only loaded
      # plugins appear (a plugin that failed to load contributes no capabilities), and each carries only the gate values
      # an agent enumerates to learn what the plugin does: node-rule node types, dynamic-return receivers,
      # type-specifier methods, and produced / consumed facts.
      def capabilities_json
        JsonText.pretty(
          JsonDocument.stamp(
            {
              "configuration" => @configuration_path,
              "capabilities" => loaded_rows.map { |row| capabilities_json_for(row) }
            },
            mode: "capabilities"
          )
        )
      end

      def capabilities_text
        lines = ["Plugin capability catalogue (ADR-37 narrow extension protocols)", ""]
        loaded = loaded_rows
        if loaded.empty?
          lines << "  (no plugins loaded)"
        else
          loaded.each_with_index do |row, index|
            lines.concat(capability_lines(row))
            lines << "" unless index == loaded.size - 1
          end
        end
        lines.join("\n")
      end

      private

      def loaded_rows
        @rows.select { |r| r[:status] == :loaded }
      end

      def capability_lines(row)
        lines = ["  #{row[:id]}  v#{row[:version]}  (#{row[:gem]})"]
        capability_surfaces(row).each { |surface| lines << "        #{surface}" }
        lines << "        (no narrow extension protocols declared)" if lines.size == 1
        lines
      end

      # The non-empty capability surfaces for a plugin, each as a `label: a, b, c` string. Data-driven so the catalogue
      # stays a single source of truth shared between the text and JSON views.
      def capability_surfaces(row)
        [
          ["node_rule", row[:node_rule_types]],
          ["dynamic_return receivers", row[:dynamic_return_receivers]],
          ["narrowing_facts methods", row[:narrowing_facts_methods]],
          ["produces", row[:produces]],
          ["consumes", row[:consumes]]
        ].filter_map { |label, values| "#{label}: #{values.join(', ')}" if values.any? }
      end

      def capabilities_json_for(row)
        {
          "id" => row[:id],
          "gem" => row[:gem],
          "version" => row[:version],
          "node_rule_types" => row[:node_rule_types],
          "dynamic_return_receivers" => row[:dynamic_return_receivers],
          "narrowing_facts_methods" => row[:narrowing_facts_methods],
          "produces" => row[:produces],
          "consumes" => row[:consumes]
        }
      end

      def header
        loaded = @rows.count { |r| r[:status] == :loaded }
        errored = @rows.count { |r| r[:status] == :load_error }
        config = @configuration_path || "(no .rigor.yml found; using defaults)"
        "Plugin activation report\n  " \
          "configuration: #{config}\n  " \
          "loaded: #{loaded}    load-error: #{errored}"
      end

      def footer
        errored = @rows.select { |r| r[:status] == :load_error }
        if errored.empty?
          "All configured plugins loaded successfully."
        else
          "#{errored.size} plugin(s) failed to load — see above. " \
            "Run with --strict to make this a CI gate."
        end
      end

      # ADR-90 — the text-view degradation warning. Printed only when the probe ran (an Inflector-consuming
      # plugin is loaded) AND inflection is unavailable; the healthy case stays quiet.
      def inflection_warning_lines
        return [] if @inflection.nil? || @inflection.fetch(:available)

        [
          "",
          "WARNING: ActiveSupport::Inflector is not loadable — inflection-dependent checks of " \
          "#{@inflection.fetch(:required_by).join(', ')} will silently produce no diagnostics.",
          "         Rigor found activesupport neither in its own gem environment nor in the project's " \
          "bundler install tree.",
          "         Fix: run `bundle install` in the analyzed project (Rigor reads vendor/bundle or " \
          ".bundle/config), or install activesupport into Rigor's gem environment."
        ]
      end

      def row_lines(row)
        marker = row[:status] == :loaded ? "OK " : "ERR"
        head = if row[:status] == :loaded
                 "  [#{marker}] #{row[:id]}  v#{row[:version]}  (#{row[:gem]})"
               else
                 "  [#{marker}] #{row[:gem]}"
               end
        lines = [head]
        lines << "        #{row[:description]}" if row[:description]
        # #194 slice 1 — the file the plugin gem loaded from, so an engine↔plugin version skew (a stale
        # installed `rigortype` shadowing a checkout's bundled plugin) is a glance, not a bisect. Shown for
        # loaded rows and for a require-succeeded-then-failed error row; omitted when unresolvable.
        lines << "        path: #{row[:path]}" if row[:path]

        if row[:status] == :load_error
          lines << "        load error: #{row[:load_error]}"
          lines << "        config: #{row[:config].inspect}" if row[:config] && !row[:config].empty?
          return lines
        end

        lines.concat(loaded_detail_lines(row))
        lines
      end

      def loaded_detail_lines(row)
        lines = []
        lines.concat(signature_paths_lines(row[:signature_paths])) if row[:signature_paths].any?
        lines.concat(receiver_and_fact_lines(row))
        lines.concat(macro_substrate_lines(row))
        lines.concat(extra_surface_lines(row))
        lines << "        config: #{row[:config].inspect}" if row[:config] && !row[:config].empty?
        lines
      end

      def receiver_and_fact_lines(row)
        lines = []
        lines << "        open_receivers: #{row[:open_receivers].join(', ')}" if row[:open_receivers].any?
        lines << "        owns_receivers: #{row[:owns_receivers].join(', ')}" if row[:owns_receivers].any?
        lines.concat(per_invocation_lines(row))
        lines << "        produces: #{row[:produces].join(', ')}" if row[:produces].any?
        lines << "        consumes: #{row[:consumes].join(', ')}" if row[:consumes].any?
        lines.concat(narrow_protocol_lines(row))
        lines
      end

      # ADR-125 — the per-invocation classes a plugin vouches for, and the macros whose arguments name a method that is
      # not one of their actions.
      def per_invocation_lines(row)
        lines = []
        if row[:per_invocation_classes].any?
          lines << "        per_invocation_classes: #{row[:per_invocation_classes].join(', ')}"
        end
        if row[:per_invocation_non_action_macros].any?
          lines << "        per_invocation_non_action_macros: #{row[:per_invocation_non_action_macros].join(', ')}"
        end
        lines
      end

      # ADR-37 narrow extension protocols (node_rule / dynamic_return / narrowing_facts). Surfaced in the full report
      # alongside the declarative surfaces; `--capabilities` is the focused view.
      def narrow_protocol_lines(row)
        lines = []
        lines << "        node_rule: #{row[:node_rule_types].join(', ')}" if row[:node_rule_types].any?
        if row[:dynamic_return_receivers].any?
          lines << "        dynamic_return receivers: #{row[:dynamic_return_receivers].join(', ')}"
        end
        if row[:narrowing_facts_methods].any?
          lines << "        narrowing_facts methods: #{row[:narrowing_facts_methods].join(', ')}"
        end
        lines
      end

      def extra_surface_lines(row)
        lines = []
        lines << "        protocol_contracts: #{row[:protocol_contracts]}" if row[:protocol_contracts].positive?
        lines << "        source_rbs_synthesizer: yes" if row[:source_rbs_synthesizer]
        lines << "        type_node_resolvers: #{row[:type_node_resolvers]}" if row[:type_node_resolvers].positive?
        if row[:hkt_registrations].positive? || row[:hkt_definitions].positive?
          lines << "        hkt: #{row[:hkt_registrations]} registration(s), #{row[:hkt_definitions]} definition(s)"
        end
        lines
      end

      def signature_paths_lines(paths)
        lines = ["        signature_paths:"]
        paths.each do |entry|
          marker = entry[:exists] ? "" : " (MISSING)"
          lines << "          #{entry[:path]}  (#{entry[:rbs_files]} .rbs file(s))#{marker}"
        end
        lines
      end

      def macro_substrate_lines(row)
        parts = []
        parts << "block_as_methods=#{row[:block_as_methods]}" if row[:block_as_methods].positive?
        parts << "heredoc_templates=#{row[:heredoc_templates]}" if row[:heredoc_templates].positive?
        parts << "trait_registries=#{row[:trait_registries]}" if row[:trait_registries].positive?
        return [] if parts.empty?

        ["        macro substrate: #{parts.join(', ')}"]
      end

      def row_json(row)
        {
          "gem" => row[:gem],
          "status" => row[:status].to_s,
          "id" => row[:id],
          "version" => row[:version],
          "description" => row[:description],
          # #194 slice 1 — additive per-row provenance; null when the resolver could not pin the file (a
          # require failure, or an entry-file basename differing from the gem name).
          "path" => row[:path],
          "config" => row[:config],
          "signature_paths" => row[:signature_paths].map do |sp|
            { "path" => sp[:path], "exists" => sp[:exists], "rbs_files" => sp[:rbs_files] }
          end,
          "produces" => row[:produces],
          "consumes" => row[:consumes],
          "block_as_methods" => row[:block_as_methods],
          "heredoc_templates" => row[:heredoc_templates],
          "trait_registries" => row[:trait_registries],
          "type_node_resolvers" => row[:type_node_resolvers],
          "hkt_registrations" => row[:hkt_registrations],
          "hkt_definitions" => row[:hkt_definitions],
          "protocol_contracts" => row[:protocol_contracts],
          "source_rbs_synthesizer" => row[:source_rbs_synthesizer],
          "node_rule_types" => row[:node_rule_types],
          "dynamic_return_receivers" => row[:dynamic_return_receivers],
          "narrowing_facts_methods" => row[:narrowing_facts_methods],
          "load_error" => row[:load_error]
        }.merge(receiver_json(row))
      end

      # ADR-125 — the per-invocation keys are additive; an empty array when the plugin declares none.
      def receiver_json(row)
        {
          "open_receivers" => row[:open_receivers],
          "owns_receivers" => row[:owns_receivers],
          "per_invocation_classes" => row[:per_invocation_classes],
          "per_invocation_non_action_macros" => row[:per_invocation_non_action_macros]
        }
      end

      def summary
        {
          "total" => @rows.size,
          "loaded" => @rows.count { |r| r[:status] == :loaded },
          "load_error" => @rows.count { |r| r[:status] == :load_error }
        }
      end
    end
  end
end
