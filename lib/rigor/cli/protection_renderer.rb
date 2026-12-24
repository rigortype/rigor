# frozen_string_literal: true

require "json"

require_relative "../json_text"
require_relative "../inference/dynamic_origin"
require_relative "json_document"

module Rigor
  class CLI
    # Renders an {ProtectionReport} (ADR-63 Tier 1) as text or JSON. The text form leads with the protected ratio, then
    # the highest-traffic untyped dispatches ("add a type here"), then the lowest-protected files. The framing is always
    # *where to add a type*, never "your code is broken".
    class ProtectionRenderer
      TOP_CALLS = 15
      TOP_FILES = 10

      # ADR-73 P6 / ADR-75 WD2 — the actionable axis for each tractability category, shown next to a hole's origin so a
      # user knows whether (and how) a type can close it.
      TRACTABILITY_HINTS = {
        Inference::DynamicOrigin::ADD_RBS => "add RBS",
        Inference::DynamicOrigin::ENABLE_PLUGIN => "enable a plugin / pre_eval",
        Inference::DynamicOrigin::ENGINE_GAP => "engine gap — report it",
        Inference::DynamicOrigin::WITHHELD => "withheld by an engine rule"
      }.freeze

      def initialize(out:)
        @out = out
      end

      def render(report, format:)
        format == "json" ? render_json(report) : render_text(report)
      end

      private

      def render_json(report)
        @out.puts(JsonText.pretty(JsonDocument.stamp(report.to_h, mode: "protection")))
      end

      def render_text(report)
        pct = (report.ratio * 100).round(1)
        @out.puts "Type-protection coverage (Tier 1 — dispatch-site receiver concreteness)"
        @out.puts "  protected dispatch sites: #{report.total_protected} / #{report.grand_total}  (#{pct}%)"
        @out.puts "  (protected = Rigor can catch a wrong call here; an upper bound on real protection)"
        render_lower_bound_typed(report)
        render_unattributed(report)
        render_untyped_calls(report)
        render_files(report)
      end

      # ADR-67 WD6b (issue #263) — a sub-bucket WITHIN `protected`, never a move out of it: these sites'
      # receiver types are call-site lower bounds (an undeclared parameter seeded from its callers), so the
      # negative in-body rules decline on them — no diagnostic actually fires here yet. Silent when zero, the
      # normal `check` / unseeded-scope case.
      def render_lower_bound_typed(report)
        m = report.total_lower_bound_typed
        return if m.zero?

        @out.puts "  protected #{report.total_protected} (of which #{m} lower-bound-typed — " \
                  "no negative-rule teeth, ADR-67 WD6b)"
      end

      # Issue #3553 — the holes no recorded cause accounts for (experimental). Silent when there is no hole.
      def render_unattributed(report)
        holes = report.total_unprotected
        return if holes.zero?

        pct = (report.unattributed_share * 100).round(1)
        @out.puts "  unattributed holes: #{report.unattributed} / #{holes}  (#{pct}%; no recorded cause — experimental)"
      end

      def render_untyped_calls(report)
        calls = report.untyped_calls
        return if calls.empty?

        @out.puts "\nAdd a type here — methods most often called on an untyped receiver:"
        render_tractability_summary(report)
        calls.first(TOP_CALLS).each do |call|
          label = origin_label(call.dynamic_origin)
          @out.puts format("  %<count>-5d #%<method>s   e.g. %<sites>s%<label>s",
                           count: call.count, method: call.method_name,
                           sites: call.examples.join("  "), label: label)
        end
        @out.puts "  (#{calls.size - TOP_CALLS} more)" if calls.size > TOP_CALLS
      end

      def render_tractability_summary(report)
        summary = report.tractability_summary
        return if summary.empty?

        parts = summary.sort_by { |_, n| -n }.map { |axis, n| "#{n} #{axis.to_s.tr('_', '-')}" }
        @out.puts "  by tractability: #{parts.join(' · ')}  (add-rbs = closable with a type)"
      end

      def origin_label(origin)
        return "" if origin.nil?

        tractability = Inference::DynamicOrigin.tractability(origin)
        hint = tractability ? " → #{TRACTABILITY_HINTS[tractability]}" : ""
        "  [#{origin.to_s.tr('_', '-')}#{hint}]"
      end

      def render_files(report)
        worst = report.files.reject { |f| f.unprotected_count.zero? }.sort_by(&:ratio).first(TOP_FILES)
        return if worst.empty?

        @out.puts "\nLeast-protected files:"
        worst.each do |file|
          total = file.protected_count + file.unprotected_count
          @out.puts format("  %<pct>5.1f%%  %<path>s  (%<n>d/%<total>d protected)",
                           pct: file.ratio * 100, path: file.path, n: file.protected_count, total: total)
        end
      end
    end
  end
end
