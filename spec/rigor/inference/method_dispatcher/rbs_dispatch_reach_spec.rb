# frozen_string_literal: true

require "spec_helper"
require "prism"

# ADR-116 WD14 I4 (#3487, slice S1): in the RBS tier, only `RbsDispatch::Reach` asks a selector.
#
# - I4(a): of the tier's files (`rbs_dispatch.rb` and `rbs_dispatch/`), a selection entry ({RbsDispatchReach::ENTRIES})
#   is called only inside the `module Reach` body, and `InterfaceShape.accepting` only at its two pinned sites, which
#   pick an interface member's overloads before `Resolved` exists. Selection itself stays in `OverloadSelector`, with
#   `FacetDistribution` and `SplatArity` inside its loop, so the selector's own files are not the tier's.
# - I4(b): each reach function names the entries its call tree inside `Reach` reaches, pinned per function. A rule
#   added to one path by a new selector call changes its row; one added by a branch or an argument is the parity
#   fixture's (`dispatch_parity_spec.rb`, which also holds `Reach::RULES` to the fixture rows: I4(c)).
#
# Read with Prism after `call_ladder`'s pin, so a comment or a string naming an entry is not a call.
module RbsDispatchReach
  ROOT = File.expand_path("../../../..", __dir__)
  TIER = "lib/rigor/inference/method_dispatcher/rbs_dispatch.rb"
  TIER_FILES = [TIER, *Dir.glob("lib/rigor/inference/method_dispatcher/rbs_dispatch/*.rb", base: ROOT).sort].freeze
  # P1 moved `module Reach` out of `TIER` into its own file.
  REACH = "lib/rigor/inference/method_dispatcher/rbs_dispatch/reach.rb"

  ENTRIES = {
    "OverloadSelector" => %w[select select_candidates select_declared contested_matches],
    "KeywordArguments" => %w[distributions],
    "ArgumentDistribution" => %w[lists],
    "FacetDistribution" => %w[select],
    "SplatArity" => %w[expansions]
  }.freeze

  # The methods `InterfaceShape.accepting` is called from: the return path's interface dispatch and the probe's lookup.
  ACCEPTING_SITES = %w[dispatch_interface probe_definition].freeze

  # Reach function => the entries its call tree names.
  REACHED = {
    return_reach: %w[ArgumentDistribution.lists FacetDistribution.select KeywordArguments.distributions
                     OverloadSelector.contested_matches OverloadSelector.select OverloadSelector.select_candidates
                     OverloadSelector.select_declared],
    block_reach: %w[ArgumentDistribution.lists FacetDistribution.select KeywordArguments.distributions
                    OverloadSelector.contested_matches OverloadSelector.select_declared]
  }.freeze

  module_function

  def nodes(node, found = [], &)
    found << node if yield(node)
    node.compact_child_nodes.each { |child| nodes(child, found, &) }
    found
  end

  def parse(path) = Prism.parse(File.read(File.join(ROOT, path))).value

  # `Receiver.name` for a call on a bare or qualified constant, else nil.
  def entry_name(call)
    receiver = call.receiver
    constant = receiver.is_a?(Prism::ConstantReadNode) || receiver.is_a?(Prism::ConstantPathNode)
    "#{receiver.name}.#{call.name}" if constant
  end

  def selection_entry?(call)
    owner, name = entry_name(call)&.split(".", 2)
    owner && ENTRIES.fetch(owner, []).include?(name)
  end

  def covers?(outer, inner)
    outer.location.start_offset <= inner.location.start_offset && inner.location.end_offset <= outer.location.end_offset
  end

  def calls(root) = nodes(root) { |n| n.is_a?(Prism::CallNode) }

  def reach_module(root) = nodes(root) { |n| n.is_a?(Prism::ModuleNode) && n.constant_path.slice == "Reach" }.first

  # The selection entries called outside `module Reach`, as `path:line Receiver.name`, and the methods
  # `InterfaceShape.accepting` is called from.
  def stray_entries
    accepting = []
    stray = TIER_FILES.flat_map do |path|
      root = parse(path)
      reach = reach_module(root)
      defs = nodes(root) { |n| n.is_a?(Prism::DefNode) }
      calls(root).filter_map do |call|
        if entry_name(call) == "InterfaceShape.accepting"
          accepting << defs.select { |d| covers?(d, call) }.max_by { |d| d.location.start_offset }&.name.to_s
          next
        end
        next unless selection_entry?(call)
        next if reach && covers?(reach, call)

        "#{path}:#{call.location.start_line} #{entry_name(call)}"
      end
    end
    [stray, accepting.sort]
  end

  # Function => the selection entries its call tree inside `Reach` names, through the receiverless calls to the
  # module's own methods.
  def reached_entries
    defs = nodes(reach_module(parse(REACH))) { |n| n.is_a?(Prism::DefNode) }.to_h { |d| [d.name, d] }
    REACHED.keys.to_h { |function| [function, call_tree_entries(function, defs)] }
  end

  def call_tree_entries(function, defs)
    seen = Set[function]
    queue = [function]
    named = Set.new
    until queue.empty?
      calls(defs.fetch(queue.shift)).each do |call|
        named << entry_name(call) if selection_entry?(call)
        queue << call.name if call.receiver.nil? && defs.key?(call.name) && seen.add?(call.name)
      end
    end
    named.to_a.sort
  end
end

RSpec.describe "ADR-116 WD14 I4: only Reach asks a selector in the RBS tier" do
  it "calls no selection entry outside module Reach, and InterfaceShape.accepting at its two sites (I4(a))" do
    stray, accepting = RbsDispatchReach.stray_entries
    expect(stray).to be_empty
    expect(accepting).to eq(RbsDispatchReach::ACCEPTING_SITES.sort)
  end

  it "pins the entries each reach function's call tree names (I4(b))" do
    expect(RbsDispatchReach.reached_entries).to eq(RbsDispatchReach::REACHED)
  end

  describe "the reader" do
    it "sees a qualified and a bare entry call, and not a comment or a string" do
      root = Prism.parse(<<~RUBY).value
        # OverloadSelector.select(x)
        "OverloadSelector.select(x)"
        OverloadSelector.select(x)
        MethodDispatcher::KeywordArguments.distributions(a)
        KeywordArguments.positional(a)
      RUBY
      found = RbsDispatchReach.calls(root).select { |c| RbsDispatchReach.selection_entry?(c) }
      expect(found.map { |c| RbsDispatchReach.entry_name(c) })
        .to eq(%w[OverloadSelector.select KeywordArguments.distributions])
    end
  end
end
