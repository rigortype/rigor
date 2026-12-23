# frozen_string_literal: true

require "spec_helper"
require "prism"

# ADR-116 WD14 I1, I2 and I13 (#3487, slices M3, F1, S1 and P1): the modules the RBS tier's pure moves created, F1's
# `Resolved` and S1's `Reach` form a declared graph. P1 moved `Reach` into `rbs_dispatch/reach.rb`, beside the two
# consumers of what it reaches, `ReturnTranslation` and `BlockProbe`.
#
# - I1: each module names, of the tier, only the modules its row of {RbsDispatchLayering::EDGES} lists, and never
#   `RbsDispatch` itself. A nested module still sees `RbsDispatch`'s own constants lexically, so a bare constant it
#   reads that `rbs_dispatch.rb` defines and the module does not is a reach back into the tier too.
# - I13: an identity sentinel (a constant holding `Object.new`) has one owner, listed in {RbsDispatchLayering::SENTINELS}.
# - I2: each module's public list is pinned; it shrinks freely and grows only with an amendment.
#
# Read with Prism, so a comment or a string naming a module is not an edge.
module RbsDispatchLayering
  ROOT = File.expand_path("../../../..", __dir__)
  TIER = "lib/rigor/inference/method_dispatcher/rbs_dispatch.rb"
  NESTED = "lib/rigor/inference/method_dispatcher/rbs_dispatch"

  # Module => [its file, the tier modules it may name].
  EDGES = {
    "MethodLookup" => ["#{NESTED}/method_lookup.rb", []],
    # #1795: what one argument says of a variable nested in a parameter's type.
    "NestedTypeVars" => ["#{NESTED}/nested_type_vars.rb", []],
    "TypeVarBinding" => ["#{NESTED}/type_var_binding.rb", ["NestedTypeVars"]],
    # M2: the `sum` reading shares `value_classes` rather than keep a copy of it.
    "EnumerableSum" => ["#{NESTED}/enumerable_sum.rb", ["TypeVarBinding"]],
    "ReceiverProjection" => ["#{NESTED}/receiver_projection.rb", []],
    # F1: the value each path builds after its own lookup.
    "Resolved" => ["#{NESTED}/resolved.rb", []],
    # S1: the two reach functions name no consumer of what they reach.
    "Reach" => ["#{NESTED}/reach.rb", []],
    # P1: the return path's consumer of what `Reach` reached.
    "ReturnTranslation" => ["#{NESTED}/return_translation.rb", %w[EnumerableSum Reach TypeVarBinding]],
    # P1: the block-parameter probe, with its own lookup, projection and `Resolved`.
    "BlockProbe" => ["#{NESTED}/block_probe.rb",
                     %w[BlockSignature MethodLookup Reach ReceiverProjection Resolved TypeVarBinding]],
    # M3: the RBS ancestry a hook may come from.
    "ArrayConversion" => ["lib/rigor/inference/array_conversion.rb", ["MethodLookup"]],
    "BlockSignature" => ["lib/rigor/inference/block_signature.rb", []]
  }.freeze

  TIER_NAMES = (EDGES.keys + ["RbsDispatch"]).freeze

  # Sentinel constant => the module that owns it.
  SENTINELS = { "NOT_DISTRIBUTED" => "Reach", "OVER_LIMIT" => "Reach", "UNMATCHED" => "Reach" }.freeze

  PUBLIC = {
    "MethodLookup" => %i[def_declaration lookup_method rbs_instance_ancestor_names],
    "NestedTypeVars" => %i[read solve],
    "TypeVarBinding" => %i[compose_singleton_arg_type_vars compose_type_vars value_classes],
    "EnumerableSum" => %i[class_level_sum combining_overload?],
    "ReceiverProjection" => %i[build_type_vars interface_method interface_type_vars receiver_descriptor],
    "Resolved" => %i[for_block for_return],
    "Reach" => %i[block_reach return_reach],
    "ReturnTranslation" => %i[merged_return_type translate_return_type],
    "BlockProbe" => %i[probe_block_param_types],
    "ArrayConversion" => %i[array_conversion_free?]
  }.freeze

  module_function

  def nodes(source, &)
    found = []
    walk = lambda do |node|
      found << node if yield(node)
      node.compact_child_nodes.each { |child| walk.call(child) }
    end
    walk.call(Prism.parse(source).value)
    found
  end

  # The constant references a source makes, as segment lists (`MethodDispatcher::RbsDispatch::MethodLookup` is three
  # segments): each outermost constant path and each bare constant read outside one, leaving out the `module` /
  # `class` headers that declare the nesting.
  def references(source)
    headers = nodes(source) { |n| n.is_a?(Prism::ModuleNode) || n.is_a?(Prism::ClassNode) }.map(&:constant_path)
    paths = nodes(source) { |n| n.is_a?(Prism::ConstantPathNode) }
    outermost = paths.reject { |p| within?(p, headers) || within?(p, paths.reject { |o| o.equal?(p) }) }
    reads = nodes(source) { |n| n.is_a?(Prism::ConstantReadNode) }.reject { |r| within?(r, headers) || within?(r, paths) }
    outermost.map { |p| p.slice.delete_prefix("::").split("::") } + reads.map { |r| [r.name.to_s] }
  end

  def within?(node, outers) = outers.any? { |outer| outer.equal?(node) || covers?(outer, node) }

  def covers?(outer, inner)
    outer.location.start_offset <= inner.location.start_offset && inner.location.end_offset <= outer.location.end_offset
  end

  # The bare constant names a source reads (a `ConstantReadNode` outside any path and outside a header).
  def bare_reads(source)
    references(source).select { |segments| segments.size == 1 }.map(&:first)
  end

  def defined_constants(source)
    nodes(source) { |n| n.is_a?(Prism::ConstantWriteNode) }.map { |n| n.name.to_s }
  end

  # The tier modules a source names: of each reference, its last segment that is one (a path through
  # `RbsDispatch` to `MethodLookup` names `MethodLookup`), the module itself aside.
  def tier_edges(source, own)
    named = references(source).filter_map { |segments| segments.rfind { |name| TIER_NAMES.include?(name) } }
    (named.uniq - [own]).sort
  end

  def read(path) = File.read(File.join(ROOT, path))

  # The source of module `name` in `path`: the whole file, or for a module still nested in the tier's file, the body of
  # its `module` node there.
  def module_source(name, path)
    source = read(path)
    return source unless path == TIER && name != "RbsDispatch"

    nodes(source) { |n| n.is_a?(Prism::ModuleNode) && n.constant_path.slice == name }.first.slice
  end

  # The innermost `module` or `class` a node is written in, by its last name segment.
  def owner_of(node, source)
    scopes = nodes(source) { |n| n.is_a?(Prism::ModuleNode) || n.is_a?(Prism::ClassNode) }
    scopes.select { |scope| covers?(scope, node) }.max_by { |scope| scope.location.start_offset }
          .constant_path.slice.split("::").last
  end
end

RSpec.describe "ADR-116 WD14: the RBS tier's module graph" do
  let(:tier_constants) { RbsDispatchLayering.defined_constants(RbsDispatchLayering.read(RbsDispatchLayering::TIER)) }

  RbsDispatchLayering::EDGES.each do |name, (path, allowed)|
    it "lets #{name} name only #{allowed.empty? ? 'none' : allowed.join(', ')} of the tier (I1)" do
      source = RbsDispatchLayering.module_source(name, path)
      expect(RbsDispatchLayering.tier_edges(source, name)).to eq(allowed.sort)
    end

    it "lets #{name} read no constant only rbs_dispatch.rb defines (I1)" do
      source = RbsDispatchLayering.module_source(name, path)
      foreign = tier_constants - RbsDispatchLayering.defined_constants(source)
      expect(RbsDispatchLayering.bare_reads(source).uniq & foreign).to be_empty
    end
  end

  it "gives every identity sentinel one owner (I13)" do
    paths = ([RbsDispatchLayering::TIER] + RbsDispatchLayering::EDGES.values.map(&:first)).uniq
    owners = paths.flat_map do |path|
      source = RbsDispatchLayering.read(path)
      sentinels = RbsDispatchLayering.nodes(source) do |n|
        n.is_a?(Prism::ConstantWriteNode) && n.value.slice.start_with?("Object.new")
      end
      sentinels.map { |n| [n.name.to_s, RbsDispatchLayering.owner_of(n, source)] }
    end
    expect(owners.sort).to eq(RbsDispatchLayering::SENTINELS.to_a.sort)
  end

  it "pins each module's public list (I2)" do
    dispatch = Rigor::Inference::MethodDispatcher::RbsDispatch
    observed = RbsDispatchLayering::PUBLIC.keys.to_h do |name|
      owner = name == "ArrayConversion" ? Rigor::Inference::ArrayConversion : dispatch.const_get(name, false)
      [name, owner.singleton_methods(false).sort]
    end
    expect(observed).to eq(RbsDispatchLayering::PUBLIC)
  end

  describe "the reader" do
    it "sees a qualified and a bare reach back into the tier, and no header" do
      source = <<~RUBY
        module Rigor
          module Inference
            module MethodDispatcher
              module RbsDispatch
                module ReceiverProjection
                  def self.x = [RbsDispatch.interface_dispatch?, MethodDispatcher::RbsDispatch::MethodLookup, NOT_DISTRIBUTED]
                end
              end
            end
          end
        end
      RUBY
      expect(RbsDispatchLayering.tier_edges(source, "ReceiverProjection")).to eq(%w[MethodLookup RbsDispatch])
      expect(RbsDispatchLayering.bare_reads(source)).to eq(%w[RbsDispatch NOT_DISTRIBUTED])
    end
  end
end
