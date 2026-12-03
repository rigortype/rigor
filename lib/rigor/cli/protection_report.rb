# frozen_string_literal: true

require_relative "../inference/dynamic_origin"

module Rigor
  class CLI
    # ADR-63 Tier 1 — aggregates per-file {Inference::ProtectionScanner} results into a project-level protection report:
    # the protected ratio, the per-file breakdown, and a ranked "add a type here" list keyed by the method called on an
    # unprotected (`Dynamic`) receiver — the highest-traffic untyped dispatches, where a receiver annotation buys the
    # most catching power.
    #
    # `unattributed` (issue #3553, experimental) is the file's holes whose receiver carries no recorded cause.
    FileProtection = Data.define(:path, :protected_count, :unprotected_count, :ratio, :lower_bound_typed,
                                 :unattributed) do
      def initialize(unattributed: 0, **) = super
    end
    UntypedCall = Data.define(:method_name, :count, :examples, :dynamic_origin)

    ProtectionReport = Data.define(:files, :untyped_calls, :parse_errors, :cause_site_counts) do
      def total_protected = files.sum(&:protected_count)
      def total_unprotected = files.sum(&:unprotected_count)
      def grand_total = total_protected + total_unprotected
      def ratio = grand_total.zero? ? 1.0 : total_protected.to_f / grand_total

      # ADR-67 WD6b (issue #263) — total count of `protected` sites that are additionally lower-bound-typed
      # (a call-site-inferred, undeclared parameter): a sub-bucket WITHIN `total_protected`, never a move out
      # of it. `total_protected` / `ratio` are unaffected by this count.
      def total_lower_bound_typed = files.sum(&:lower_bound_typed)

      # ADR-73 P6 / ADR-82 — total dispatch-site count per tractability axis across the classified holes (those with a
      # recorded `dynamic_origin`), so a user sees at a glance how much of the untyped surface a type can actually close
      # (`add_rbs`) vs. needs a plugin (`enable_plugin`) vs. is an engine gap. Keys are omitted when zero; an
      # all-unclassified run yields `{}`. Computed per-site from `cause_site_counts` (not per method-group-dominant
      # cause) so a group with mixed causes is attributed accurately.
      def tractability_summary
        cause_site_counts.each_with_object(Hash.new(0)) do |(cause, count), acc|
          axis = cause && Inference::DynamicOrigin.tractability(cause)
          acc[axis] += count if axis
        end
      end

      # ADR-82 — per-site count of every dynamic-origin cause across all holes, including the causeless sites
      # (keyed `"none"`). Unlike `add_a_type_here`'s per-method-group dominant cause, this is an exact
      # per-site tally, so it is the faithful measure of provenance coverage (how many holes carry any cause).
      def cause_site_totals
        cause_site_counts.each_with_object({}) do |(cause, count), acc|
          acc[(cause || :none).to_s] = count
        end
      end

      # Issue #3553 (horizon claim C4) — the holes no cause accounts for: a `Dynamic` receiver with no recorded
      # `dynamic_origin` (the `"none"` row of {#cause_site_totals}), and its share of every hole. Experimental: the
      # figure is the v0.5.0 baseline the cause slices shrink, and it reaches 0 when every `Dynamic` has a cause.
      def unattributed = cause_site_counts.fetch(nil, 0)

      def unattributed_share
        holes = total_unprotected
        holes.zero? ? 0.0 : unattributed.to_f / holes
      end

      def to_h
        {
          "protected" => total_protected,
          "unprotected" => total_unprotected,
          "protection_ratio" => ratio.round(4),
          "lower_bound_typed" => total_lower_bound_typed,
          "tractability_summary" => tractability_summary.transform_keys(&:to_s),
          "cause_site_counts" => cause_site_totals,
          "unattributed" => unattributed,
          "unattributed_share" => unattributed_share.round(4),
          "files" => files.map { |f| file_entry(f) },
          "add_a_type_here" => untyped_calls.map { |c| call_entry(c) },
          "parse_errors" => parse_errors
        }
      end

      private

      def file_entry(file)
        { "path" => file.path, "protected" => file.protected_count,
          "unprotected" => file.unprotected_count, "ratio" => file.ratio.round(4),
          "lower_bound_typed" => file.lower_bound_typed, "unattributed" => file.unattributed }
      end

      def call_entry(call)
        entry = { "method" => call.method_name, "count" => call.count, "examples" => call.examples }
        if call.dynamic_origin
          entry["dynamic_origin"] = call.dynamic_origin
          tractability = Inference::DynamicOrigin.tractability(call.dynamic_origin)
          entry["tractability"] = tractability if tractability
        end
        entry
      end
    end

    class ProtectionAccumulator
      def initialize
        @files = []
        @calls = Hash.new { |h, k| h[k] = { count: 0, examples: [], origins: Hash.new(0) } }
        @cause_site_counts = Hash.new(0)
        @parse_errors = []
      end

      def absorb(path, file_result)
        @files << FileProtection.new(
          path: path, protected_count: file_result.protected_count,
          unprotected_count: file_result.unprotected_count, ratio: file_result.ratio,
          lower_bound_typed: file_result.lower_bound_typed,
          unattributed: file_result.sites.count { |site| site.dynamic_origin.nil? }
        )
        file_result.sites.each do |site|
          bucket = @calls[site.method_name]
          bucket[:count] += 1
          bucket[:examples] << "#{path}:#{site.line}" if bucket[:examples].size < 3
          bucket[:origins][site.dynamic_origin] += 1 if site.dynamic_origin
          @cause_site_counts[site.dynamic_origin] += 1
        end
      end

      def record_parse_error(path, errors)
        record_parse_error_count(path, errors.size)
      end

      # Count-based variant for the fork-pool path, where a worker carries only the marshalable error count
      # (see {ProtectionForkScan::ParseError}), not the Prism error objects.
      def record_parse_error_count(path, count)
        @parse_errors << { "path" => path, "errors" => count }
      end

      def to_report
        calls = @calls.map do |method, v|
          origin = v[:origins].max_by { |_, count| count }&.first
          UntypedCall.new(method_name: method, count: v[:count], examples: v[:examples],
                          dynamic_origin: origin)
        end
        untyped = calls.sort_by { |c| [-c.count, c.method_name] }
        ProtectionReport.new(files: @files, untyped_calls: untyped, parse_errors: @parse_errors,
                             cause_site_counts: @cause_site_counts)
      end
    end
  end
end
