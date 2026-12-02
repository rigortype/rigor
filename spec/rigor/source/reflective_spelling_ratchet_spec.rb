# frozen_string_literal: true

# ADR-132 WD5 — the source ratchet. Where `lib/` writes a reflective spelling outside the seam
# (`lib/rigor/source/reflective_call.rb`), one row per site, at the counts it had when the seam landed (132-S0). The
# scan and what a row counts are `spec/support/reflective_spelling_scan.rb`.
#
# A count that differs in either direction fails, so a slice that ports a site lowers its row in the same change, and
# a new list of sender names outside the seam cannot land unnoticed. A site counts as ported only when its row here is
# gone and its column of `spec/rigor/inference/reflective_spelling_matrix_spec.rb` has no exception the view's answer
# would remove.
#
# A row whose second element is a reason is not a reflective recognition: a Hash key named `method`, a kind tag, a
# method of Rigor's own, or a type-level reading WD6 allowlists. It is a row of its own so that it cannot hide a real
# use in the same file. A `copy` / `node_new` row is a node minted outside the parser; WD5 allows them only at these
# callers.

require "spec_helper"
require_relative "../../support/reflective_spelling_scan"

module ReflectiveSpellingRatchet
  DEPENDENCY_KIND = "the `:method` kind of a dependency row"
  FRAME_KIND = "a reachability frame kind (`:instance_method`, `:singleton_method`)"
  HASH_KEY = "a Hash key or keyword argument named `method`"
  LENS_KIND = "the Lens site kind `\"method\"`"
  TRACE_KIND = "the trace event kind `:bind`"
  OWN_FIELD = "`attr_reader :method`, a field of Rigor's own"
  OWN_METHOD = "`private_class_method :bind`, a method of Rigor's own"
  TYPE_LEVEL = "type-level: a method name read on a receiver type, not on a node (WD6 allowlists it)"
  GENUINE_SEND_CHECK = "WD3's genuine-`send` check asks the method tables for `send`; it stays with the consumer"
  COPY_ADAPTER = "D3: the quarantined `copy` adapter of the alias floor"
  COUNTERPART_COPY = "D3: the counterpart copy `StatementEvaluator` passes to `type_of`"
  RECEIVER_READ = "a receiver write re-read as its read node (narrowing), not a reflective spelling"
  HANDLE_COPY = "`OpaqueMutation.method_object_target` reads `recv.method(:m).call` as a copied `recv.m` call"

  # `"path#site" => [{ kind => count }, reason]`, generated from the scan when 132-S0 landed.
  ROWS = {
    "rigor/analysis/check_rules/rebinding_block_callees.rb#SEND_CALLS" => [{ sender: 3 }, nil],
    "rigor/analysis/check_rules/rebinding_block_callees/dispatch.rb#BOUND_METHOD_READERS" => [{ reader: 3 }, nil],
    "rigor/analysis/check_rules/rebinding_block_callees/dispatch.rb#METHOD_OBJECT_CALLS" => [{ binder: 1 }, nil],
    "rigor/analysis/check_rules/rebinding_block_callees/dispatch.rb#METHOD_READERS" => [{ reader: 5 }, nil],
    "rigor/analysis/check_rules/rebinding_block_callees/dispatch.rb#METHOD_WRAPPERS" => [{ binder: 1 }, nil],
    "rigor/analysis/check_rules/return_in_ensure_collector.rb#REFLECTIVE_SEND_CALL_NAMES" => [{ sender: 3 }, nil],
    "rigor/analysis/check_rules/ruby_deprecations.rb#SEND_NAMES" => [{ sender: 2 }, nil],
    "rigor/analysis/check_rules/source_arity.rb#settle_by_definitions" => [{ reader: 1 }, DEPENDENCY_KIND],
    "rigor/analysis/reachability/scan.rb#SENDS" => [{ sender: 3 }, nil],
    "rigor/analysis/reachability/scan.rb#def_self_kind" => [{ reader: 3 }, FRAME_KIND],
    "rigor/analysis/reachability/scan.rb#self_lookup" => [{ reader: 2 }, FRAME_KIND],
    "rigor/cli/fused_protection_renderer.rb#render_unprotected" => [{ reader: 1 }, HASH_KEY],
    "rigor/cli/fused_protection_report.rb#to_h" => [{ reader: 1 }, HASH_KEY],
    "rigor/cli/mutation_protection_renderer.rb#render_missed" => [{ reader: 1 }, HASH_KEY],
    "rigor/cli/mutation_protection_report.rb#to_h" => [{ reader: 1 }, HASH_KEY],
    "rigor/cli/protection_renderer.rb#render_untyped_calls" => [{ reader: 1 }, HASH_KEY],
    "rigor/cli/protection_report.rb#to_h" => [{ reader: 1 }, HASH_KEY],
    "rigor/cli/trace_command.rb#DEFAULT_KINDS" => [{ binder: 1 }, TRACE_KIND],
    "rigor/cli/trace_renderer.rb#accumulate_locals" => [{ binder: 1 }, TRACE_KIND],
    "rigor/cli/trace_renderer.rb#describe_dispatch" => [{ reader: 1 }, HASH_KEY],
    "rigor/cli/trace_renderer.rb#describe_event" => [{ binder: 1 }, TRACE_KIND],
    "rigor/effects/unit_scan.rb#DEFERRED_SELECTORS" => [{ sender: 3 }, nil],
    "rigor/effects/unit_scan.rb#REFLECTIVE_SEND" => [{ sender: 3 }, nil],
    "rigor/inference/alias_mutation_floor.rb#SEND_NAMES" => [{ sender: 3 }, nil],
    "rigor/inference/alias_mutation_floor.rb#literal_send_target" => [{ copy: 2 }, COPY_ADAPTER],
    "rigor/inference/alias_mutation_floor/site_collector.rb#KEEPING_CALLS" => [{ sender: 3 }, nil],
    "rigor/inference/builtins/proc_catalog.rb#PROC_CATALOG" => [{ binder: 2 }, TYPE_LEVEL],
    "rigor/inference/call_ladder/literal_send.rb#LITERAL_SEND_SELECTORS" => [{ sender: 3 }, nil],
    "rigor/inference/call_ladder/literal_send.rb#try_call" => [{ sender: 1 }, nil],
    "rigor/inference/call_ladder/refined.rb#REFINED_NAMING_CALLS" => [{ reader: 2, sender: 3 }, nil],
    "rigor/inference/callee_write_census.rb#OPAQUE" => [{ reader: 2, sender: 3 }, nil],
    "rigor/inference/callee_write_census.rb#SENDS" => [{ sender: 3 }, nil],
    "rigor/inference/census_foreign_block.rb#SEND_CALLS" => [{ sender: 3 }, nil],
    "rigor/inference/construction_escape.rb#SEND_CALLS" => [{ sender: 3 }, nil],
    "rigor/inference/flow_tracer.rb#bind" => [{ binder: 1 }, TRACE_KIND],
    "rigor/inference/flow_tracer.rb#dispatch" => [{ reader: 1 }, HASH_KEY],
    "rigor/inference/genuine_send.rb#project_definer" => [{ sender: 2 }, GENUINE_SEND_CHECK],
    "rigor/inference/genuine_send.rb#rbs_genuine?" => [{ sender: 2 }, GENUINE_SEND_CHECK],
    "rigor/inference/global_write_census.rb#SEND_CALLS" => [{ sender: 3 }, nil],
    "rigor/inference/global_writer_reach.rb#SEND_CALLS" => [{ reader: 3, sender: 3 }, nil],
    "rigor/inference/guard_rebinding.rb#CODE_RUNNING_NAMES" => [{ sender: 3 }, nil],
    "rigor/inference/ivar_writer_census.rb#SEND_CALLS" => [{ sender: 3 }, nil],
    "rigor/inference/ivar_writer_census.rb#SINGLETON_CLASS_CALLS" => [{ sender: 3 }, nil],
    "rigor/inference/last_line.rb#SENDS" => [{ sender: 3 }, nil],
    "rigor/inference/last_line/self_evidence.rb#METHOD_OBJECTS" => [{ reader: 5 }, nil],
    "rigor/inference/last_line/self_evidence.rb#NAMING_CALLS" => [{ reader: 2, sender: 3 }, nil],
    "rigor/inference/last_line/self_evidence.rb#SENDS" => [{ sender: 3 }, nil],
    "rigor/inference/last_status.rb#SENDS" => [{ sender: 3 }, nil],
    "rigor/inference/match_rebinding/calls.rb#SENDS" => [{ sender: 3 }, nil],
    "rigor/inference/match_rebinding/self_calls.rb#SENDS" => [{ sender: 3 }, nil],
    "rigor/inference/method_dispatcher/constant_folding.rb#REFLECTIVE_SEND_METHODS" => [{ sender: 3 }, TYPE_LEVEL],
    "rigor/inference/method_dispatcher/method_folding.rb#try_dispatch" => [{ reader: 1 }, TYPE_LEVEL],
    "rigor/inference/module_function_state/spellings.rb#SEND_CALLS" => [{ sender: 2 }, nil],
    "rigor/inference/narrowing.rb#write_receiver_as_read" => [{ copy: 1 }, RECEIVER_READ],
    "rigor/inference/opaque_mutation.rb#METHOD_OBJECT_NAMES" => [{ reader: 2 }, nil],
    "rigor/inference/opaque_mutation.rb#SEND_NAMES" => [{ sender: 3 }, nil],
    "rigor/inference/opaque_mutation.rb#method_object_target" => [{ copy: 1 }, HANDLE_COPY],
    "rigor/inference/project_patched_scanner.rb#<file>" => [{ binder: 1 }, OWN_METHOD],
    "rigor/inference/receiver_alias.rb#read_of" => [{ node_new: 1 }, RECEIVER_READ],
    "rigor/inference/receiver_writer_call.rb#SEND_CALLS" => [{ sender: 3 }, nil],
    "rigor/inference/recursion_rebinding.rb#REFLECTIVE_CALLS" => [{ reader: 2, sender: 3 }, nil],
    "rigor/inference/refine_census.rb#NAMING_CALLS" => [{ reader: 5 }, nil],
    "rigor/inference/refine_census.rb#SEND_CALLS" => [{ sender: 3 }, nil],
    "rigor/inference/remover_holder_scan.rb#REFLECTIVE_CALLS" => [{ reader: 1, sender: 3 }, nil],
    "rigor/inference/repeated_or_writes.rb#DYNAMIC_SEND" => [{ sender: 3 }, nil],
    "rigor/inference/repeated_or_writes.rb#METHOD_HANDLES" => [{ reader: 2 }, nil],
    "rigor/inference/return_barrier.rb#SEND_CALLS" => [{ sender: 3 }, nil],
    "rigor/inference/return_barrier.rb#block_call?" => [{ sender: 1 }, nil],
    "rigor/inference/scope_indexer.rb#DEFINER_SEND_CALLS" => [{ sender: 3 }, nil],
    "rigor/inference/scope_indexer.rb#HOOK_SEND_CALLS" => [{ sender: 3 }, nil],
    "rigor/inference/scope_indexer.rb#SEND_CALL_NAMES" => [{ sender: 3 }, nil],
    "rigor/inference/scope_indexer.rb#SURFACE_SEND_CALLS" => [{ sender: 3 }, nil],
    "rigor/inference/scope_indexer.rb#VISIBILITY_SEND_CALLS" => [{ sender: 2 }, nil],
    "rigor/inference/scope_indexer.rb#constant_public_class_method_names" => [{ sender: 1 }, nil],
    "rigor/inference/scope_indexer/class_ivar_index.rb#SEND_CALLS" => [{ sender: 3 }, nil],
    "rigor/inference/scope_indexer/mixin_tables.rb#toplevel_include_owner" => [{ sender: 1 }, nil],
    "rigor/inference/singleton_hook_definers.rb#OPAQUE_CALLS" => [{ reader: 1, sender: 3 }, nil],
    "rigor/inference/statement_evaluator.rb#DISPATCHING_CALLS" => [{ sender: 3 }, nil],
    "rigor/inference/statement_evaluator.rb#SEND_HAND_OFFS" => [{ sender: 3 }, nil],
    "rigor/inference/statement_evaluator.rb#rewritten_element" => [{ copy: 1 }, COUNTERPART_COPY],
    "rigor/inference/synthetic_method_scanner.rb#CONCERN_SEND_CALLS" => [{ sender: 3 }, nil],
    "rigor/language_server/completion_provider.rb#method_completions" => [{ reader: 1 }, HASH_KEY],
    "rigor/language_server/config_warning_announcer.rb#announce" => [{ reader: 1 }, HASH_KEY],
    "rigor/language_server/diagnostic_publisher.rb#notify" => [{ reader: 1 }, HASH_KEY],
    "rigor/language_server/inlay_hint_provider.rb#FORWARDING_CALLS" => [{ sender: 3 }, HASH_KEY],
    "rigor/language_server/loop.rb#cancel_target" => [{ reader: 1 }, HASH_KEY],
    "rigor/language_server/loop.rb#cancellable?" => [{ reader: 2 }, HASH_KEY],
    "rigor/language_server/loop.rb#content_modified?" => [{ reader: 2 }, HASH_KEY],
    "rigor/language_server/loop.rb#handle" => [{ reader: 1 }, HASH_KEY],
    "rigor/language_server/server.rb#open_external" => [{ reader: 2 }, HASH_KEY],
    "rigor/lens.rb#CAPABILITIES" => [{ reader: 1 }, LENS_KIND],
    "rigor/lens/claims.rb#bind" => [{ reader: 2 }, LENS_KIND],
    "rigor/lens/file_reader.rb#alias_original" => [{ reader: 1 }, LENS_KIND],
    "rigor/lens/file_reader.rb#alias_site" => [{ reader: 1 }, LENS_KIND],
    "rigor/lens/file_reader.rb#method_site" => [{ reader: 1 }, LENS_KIND],
    "rigor/lens/file_reader.rb#read_def" => [{ reader: 1 }, LENS_KIND],
    "rigor/lens/members.rb#member_kind" => [{ reader: 2 }, LENS_KIND],
    "rigor/mcp/server.rb#handle" => [{ reader: 1 }, HASH_KEY],
    "rigor/mcp/server.rb#handle_legacy" => [{ reader: 1 }, HASH_KEY],
    "rigor/mcp/server.rb#handle_modern" => [{ reader: 1 }, HASH_KEY],
    "rigor/plugin/effect_attribution.rb#<file>" => [{ reader: 1 }, OWN_FIELD],
    "rigor/plugin/effect_attribution.rb#to_h" => [{ reader: 1 }, HASH_KEY],
    "rigor/plugin/effect_edge.rb#<file>" => [{ reader: 1 }, OWN_FIELD],
    "rigor/plugin/effect_edge.rb#to_h" => [{ reader: 1 }, HASH_KEY],
    "rigor/plugin/inflector.rb#invoke" => [{ reader: 1 }, HASH_KEY],
    "rigor/plugin/isolation.rb#call" => [{ reader: 1 }, HASH_KEY],
    "rigor/reflection.rb#discovered_method?" => [{ reader: 1 }, DEPENDENCY_KIND],
    "rigor/reflection/local_binding.rb#NAME_DISPATCHERS" => [{ sender: 3 }, nil],
    "rigor/reflection/local_binding.rb#reflective_call?" => [{ reader: 2 }, nil],
    "rigor/scope.rb#record_cross_file_method" => [{ reader: 1 }, DEPENDENCY_KIND],
    "rigor/scope.rb#record_discovered_miss" => [{ reader: 1 }, DEPENDENCY_KIND],
    "rigor/scope/resolution_chain/relevance.rb#project_clean?" => [{ reader: 1 }, DEPENDENCY_KIND],
    "rigor/scope/resolution_chain/relevance.rb#replay" => [{ reader: 2 }, DEPENDENCY_KIND],
    "rigor/sig_gen/generator.rb#SEND_NAMES" => [{ sender: 3 }, nil],
    "rigor/sig_gen/method_candidate.rb#to_h" => [{ reader: 1 }, HASH_KEY],
    "rigor/triage.rb#report_to_h" => [{ reader: 1 }, HASH_KEY],
    "rigor/triage/catalogue.rb#h1_activesupport" => [{ reader: 1 }, HASH_KEY],
    "rigor/triage/catalogue.rb#h4_ar_relation" => [{ reader: 1 }, HASH_KEY],
    "rigor/triage/catalogue.rb#parse_undefined_method" => [{ reader: 1 }, HASH_KEY],
    "rigor/triage/catalogue.rb#top_methods" => [{ reader: 1 }, HASH_KEY],
    "rigor/triage/catalogue.rb#undefined_method_groups" => [{ reader: 1 }, HASH_KEY],
  }.freeze
end

RSpec.describe "reflective spellings outside the seam (ADR-132 WD5)" do
  def scanned = ReflectiveSpellingScan.scan(ReflectiveSpellingScan.lib_sources)

  def render(rows) = rows.map { |key, counts| "#{key.inspect} => #{counts}" }.join("\n")

  it "matches the pinned rows exactly, in both directions" do
    expected = ReflectiveSpellingRatchet::ROWS.transform_values(&:first)
    actual = scanned
    changed = (expected.keys | actual.keys).sort.filter_map do |key|
      next if expected[key] == actual[key]

      "#{key}: pinned #{expected[key].inspect}, scanned #{actual[key].inspect}"
    end
    expect(changed).to be_empty, <<~MSG
      A row moved. Lower it when a site moved onto Rigor::Source::ReflectiveCall; a new spelling outside the seam
      belongs in the seam instead. The scan now reads:

      #{changed.join("\n")}
    MSG
  end

  it "gives every row that is not a reflective recognition a reason" do
    reasons = ReflectiveSpellingRatchet::ROWS.values.map(&:last)
    expect(reasons.compact).to all(be_a(String).and(satisfy { !it.empty? }))
  end

  # The sum ADR-132 S1 lowers to zero outside the type-level allowlist.
  it "pins today's totals" do
    totals = Hash.new(0)
    ReflectiveSpellingRatchet::ROWS.each_value do |counts, reason|
      counts.each { |kind, count| totals[[kind, reason.nil?]] += count }
    end
    expect(totals[[:sender, true]]).to eq(136)
    expect(totals[[:reader, true]]).to eq(37)
    expect(totals[[:binder, true]]).to eq(2)
  end

  # A scan that read nothing, or a visitor that missed a kind, would pass the exact comparison above against an
  # empty table only; this pins that each kind is counted where it is written.
  it "counts each kind at its innermost def or constant" do
    sources = { "x.rb" => <<~RUBY }
      module M
        SENDS = %i[send __send__ public_send].freeze
        def m(o)
          o.method(:x).call(1)
          k = :bind
          ReflectiveCall::Spellings::DEFINERS.include?(k) && node.copy(name: :m) && Prism::CallNode.new
        end
        "public_method"
      end
    RUBY
    expect(ReflectiveSpellingScan.scan(sources)).to eq(
      "x.rb#SENDS" => { sender: 3 },
      "x.rb#m" => { binder: 1, copy: 1, invoker: 1, node_new: 1, role: 1 },
      "x.rb#<file>" => { reader: 1 }
    )
  end

  it "scans the whole lib tree but the seam" do
    sources = ReflectiveSpellingScan.lib_sources
    expect(sources.size).to be >= 400
    expect(sources).not_to have_key(ReflectiveSpellingScan::SEAM)
    expect(sources).to have_key("rigor/inference/return_barrier.rb")
  end
end
