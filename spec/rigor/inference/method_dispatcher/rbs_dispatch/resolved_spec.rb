# frozen_string_literal: true

require "spec_helper"
require "prism"

# ADR-116 WD14 I3 (#3487, slice F1): `RbsDispatch::Resolved` is frozen and built only by its two builders; it has no
# reader for the argument list, the block, `block_required` or a `SelfSubstitute` verdict; each builder asks
# `SelfSubstitute.for` itself; and the block probe's path names none of the return path's member declines. Read with
# Prism where the claim is about the code, so a comment naming a method is not a call.
module ResolvedShape
  ROOT = File.expand_path("../../../../..", __dir__)
  TIER = "lib/rigor/inference/method_dispatcher/rbs_dispatch.rb"
  RESOLVED = "lib/rigor/inference/method_dispatcher/rbs_dispatch/resolved.rb"

  # What only the return path asks of a member before it translates the return.
  RETURN_DECLINES = %i[method_private? inferred_return? inherited_identity_spaceship? merged_return_type].freeze

  module_function

  def nodes(path, &)
    found = []
    walk = lambda do |node|
      found << node if yield(node)
      node.compact_child_nodes.each { |child| walk.call(child) }
    end
    walk.call(Prism.parse(File.read(File.join(ROOT, path))).value)
    found
  end

  def defs(path) = nodes(path) { |n| n.is_a?(Prism::DefNode) }.to_h { |d| [d.name, d] }

  def calls_in(node)
    found = []
    walk = lambda do |n|
      found << n if n.is_a?(Prism::CallNode)
      n.compact_child_nodes.each { |child| walk.call(child) }
    end
    walk.call(node)
    found
  end

  # The `def`s of the tier's files by name. P1 moved the probe into `BlockProbe` and `Reach` into their own files, so
  # the walk reads every file of the tier.
  def tier_defs
    files = [TIER] + Dir.glob("lib/rigor/inference/method_dispatcher/rbs_dispatch/*.rb", base: ROOT).sort
    files.reduce({}) { |all, path| all.merge(defs(path)) }
  end

  # Every method name the probe's entry reaches through the tier's own `def`s, `send`'s Symbol targets included.
  def probe_reach
    tier = tier_defs
    seen = Set.new
    queue = [:probe_block_param_types]
    until queue.empty?
      name = queue.shift
      next unless seen.add?(name)

      calls_in(tier.fetch(name)).each do |call|
        queue << call.name if tier.key?(call.name)
        symbols = nodes_of(call) { |n| n.is_a?(Prism::SymbolNode) }.map { |s| s.unescaped.to_sym }
        queue.concat(symbols.select { |symbol| tier.key?(symbol) })
      end
    end
    seen
  end

  def nodes_of(node, &)
    found = []
    walk = lambda do |n|
      found << n if yield(n)
      n.compact_child_nodes.each { |child| walk.call(child) }
    end
    walk.call(node)
    found
  end

  # The names every call the probe's reach makes, `Resolved.for_block`'s body included.
  def probe_call_names
    tier = tier_defs
    names = probe_reach.flat_map { |name| calls_in(tier.fetch(name)).map(&:name) }
    names + calls_in(defs(RESOLVED).fetch(:for_block)).map(&:name)
  end

  def self_substitute_calls(builder)
    calls_in(defs(RESOLVED).fetch(builder)).select do |call|
      call.name == :for && call.receiver&.slice == "SelfSubstitute"
    end
  end

  # `rubocop:disable` directives naming `Metrics/ParameterLists`, per tier file.
  def parameter_list_disables
    files = [TIER] + Dir.glob("lib/rigor/inference/method_dispatcher/rbs_dispatch/*.rb", base: ROOT).sort
    files.to_h do |path|
      lines = File.readlines(File.join(ROOT, path))
      [path, lines.count { |line| line.match?(%r{rubocop:disable(?:-next)? Metrics/ParameterLists}) }]
    end
  end
end

RSpec.describe Rigor::Inference::MethodDispatcher::RbsDispatch::Resolved do
  let(:comb) { Rigor::Type::Combinator }
  let(:loader) do
    Rigor::Environment::RbsLoader.new(virtual_rbs: [["(spec: F1)", <<~RBS]])
      class R
        def self.make: () -> R
      end
    RBS
  end
  let(:environment) { Rigor::Environment.new(rbs_loader: loader) }
  let(:definition) { loader.singleton_definition("R").methods[:make] }
  let(:hash_receiver) { comb.nominal_of("Hash", type_args: [comb.nominal_of("Symbol"), comb.nominal_of("Integer")]) }
  let(:hash_descriptor) { ["Hash", :instance, hash_receiver.type_args] }
  let(:other_hash) { [hash_receiver] }

  def context(receiver, method_name, block_type: nil, call_node: nil, args: [])
    Rigor::Inference::MethodDispatcher::CallContext.build(
      receiver: receiver, method_name: method_name, args: args, environment: environment, block_type: block_type,
      call_node: call_node
    )
  end

  describe "I3: the value" do
    it "pins its readers: no argument list, block, block_required or verdict" do
      expect(described_class.public_instance_methods(false).sort).to eq(
        %i[call_node class_name definition environment instance_type keywords_last kind method_name reach_self
           scope selector_self self_type splats type_vars]
      )
    end

    it "is frozen" do
      resolved = described_class.for_return(definition, ["R", :singleton, []], comb.singleton_of("R"), {},
                                            context(comb.singleton_of("R"), :make), [], nil)
      expect(resolved).to be_frozen
    end

    it "is built only by its two builders" do
      expect(described_class.singleton_methods(false).sort).to eq(%i[for_block for_return])
      expect { described_class.new }.to raise_error(NoMethodError, /private method/)
    end
  end

  describe ".for_return" do
    it "takes the caller's self override over the substitute and the class" do
      override = comb.nominal_of("Object")
      resolved = described_class.for_return(definition, hash_descriptor, hash_receiver, {},
                                            context(hash_receiver, :merge!), other_hash, override)
      expect(resolved.self_type).to equal(override)
    end

    it "asks SelfSubstitute with the call's block, so a collection adder with a block keeps the raw class" do
      blockless = described_class.for_return(definition, hash_descriptor, hash_receiver, {},
                                             context(hash_receiver, :merge!), other_hash, nil)
      with_block = described_class.for_return(definition, hash_descriptor, hash_receiver, {},
                                              context(hash_receiver, :merge!, block_type: comb.nominal_of("Integer")),
                                              other_hash, nil)
      expect(blockless.self_type).to eq(hash_receiver)
      expect(with_block.self_type).to eq(comb.nominal_of("Hash"))
    end

    it "reads the class's singleton on a singleton member" do
      resolved = described_class.for_return(definition, ["R", :singleton, []], comb.singleton_of("R"), {},
                                            context(comb.singleton_of("R"), :make), [], nil)
      expect([resolved.self_type, resolved.instance_type]).to eq([comb.singleton_of("R"), comb.nominal_of("R")])
    end
  end

  describe ".for_block" do
    it "asks SelfSubstitute with no block, so a collection adder's block parameter keeps the type arguments" do
      resolved = described_class.for_block(definition, hash_descriptor, hash_receiver, {},
                                           context(hash_receiver, :merge!, block_type: comb.nominal_of("Integer")),
                                           other_hash)
      expect(resolved.self_type).to eq(hash_receiver)
    end

    it "reads RBS self in an interface member as the receiver" do
      receiver = comb.nominal_of("Object")
      resolved = described_class.for_block(definition, ["_Each", :interface, []], receiver, {},
                                           context(receiver, :each), [])
      expect(resolved.self_type).to equal(receiver)
    end

    # ADR-140 WD2: the walk reads an overload's parameters under the return path's receiver substitution.
    describe "#reach_self, the self the overloads are read with" do
      def selves(receiver, method_name)
        descriptor = ["Array", :instance, [comb.union(comb.constant_of(1), comb.constant_of(2))]]
        block = context(receiver, method_name, block_type: comb.nominal_of("Integer"))
        path = described_class.for_return(definition, descriptor, receiver, {}, block, [receiver], nil)
        probe = described_class.for_block(definition, descriptor, receiver, {}, context(receiver, method_name),
                                          [receiver])
        [path.selector_self, probe.reach_self, probe.self_type].map(&:describe)
      end

      let(:pinned) { comb.nominal_of("Array", type_args: [comb.union(comb.constant_of(1), comb.constant_of(2))]) }

      it "is the return path's widened one where the block parameter keeps the pinned arguments" do
        expect(selves(pinned, :tap)).to eq(["Array[Integer]", "Array[Integer]", "Array[1 | 2]"])
      end

      it "is the raw class for a collection adder, whose call has a block" do
        expect(selves(pinned, :concat)).to eq(["Array", "Array", "Array[1 | 2]"])
      end

      it "is the raw class where the verdict declines" do
        expect(selves(pinned, :map!)).to eq(%w[Array Array Array])
      end

      it "is the static facet of a Dynamic receiver's" do
        expect(selves(comb.dynamic(pinned), :tap).first(2)).to eq(["Array[Integer]", "Array[Integer]"])
      end
    end

    it "reads the call node's keyword hash and splats" do
      call = Prism.parse("f(*xs, k: 1)").value.statements.body.first
      args = [comb.untyped, comb.nominal_of("Hash")]
      resolved = described_class.for_block(definition, ["R", :singleton, []], comb.singleton_of("R"), {},
                                           context(comb.singleton_of("R"), :make, call_node: call, args: args), args)
      expect([resolved.keywords_last, resolved.splats]).to eq([true, [0]])
    end

    # Issue #1813 — an argument list other than the call's own is its tuple expansion (`SplatArity.tuple_expansion`):
    # it has no splat left, and the call node's keyword hash is still its last entry. Here it is as long as the
    # node's argument list, so read against it the splat would stay open.
    it "reads a spelled-out argument list as having no splats and the call's keyword hash" do
      call = Prism.parse("f(*xs, k: 1)").value.statements.body.first
      given = [comb.untyped, comb.nominal_of("Hash")]
      spelled = [comb.constant_of(1), comb.nominal_of("Hash")]
      resolved = described_class.for_block(definition, ["R", :singleton, []], comb.singleton_of("R"), {},
                                           context(comb.singleton_of("R"), :make, call_node: call, args: given),
                                           spelled)
      expect([resolved.keywords_last, resolved.splats]).to eq([true, nil])
    end
  end

  describe "#selector_self" do
    it "reads a Dynamic self's static facet" do
      dynamic = comb.dynamic(hash_receiver)
      resolved = described_class.for_return(definition, hash_descriptor, hash_receiver, {},
                                            context(hash_receiver, :size), [], dynamic)
      expect([resolved.self_type, resolved.selector_self]).to eq([dynamic, hash_receiver])
    end
  end

  describe "I3: the code" do
    it "has each builder ask SelfSubstitute itself" do
      expect(ResolvedShape.self_substitute_calls(:for_return).size).to eq(1)
      expect(ResolvedShape.self_substitute_calls(:for_block).size).to eq(1)
    end

    it "keeps the return path's member declines off the block probe's path" do
      expect(ResolvedShape.probe_reach).to include(:extract_block_param_types, :keyword_matches, :facet_matches)
      expect(ResolvedShape.probe_call_names & ResolvedShape::RETURN_DECLINES).to be_empty
    end
  end

  # F1 removed every `Metrics/ParameterLists` exemption from the tier's paths; the one left in `resolved.rb` is the
  # value's own field list, and `type_var_binding.rb`'s predates the chain. A new one needs this pin to move.
  it "pins the tier's Metrics/ParameterLists exemptions" do
    expect(ResolvedShape.parameter_list_disables).to eq(
      "lib/rigor/inference/method_dispatcher/rbs_dispatch.rb" => 0,
      "lib/rigor/inference/method_dispatcher/rbs_dispatch/block_probe.rb" => 0,
      "lib/rigor/inference/method_dispatcher/rbs_dispatch/enumerable_sum.rb" => 0,
      "lib/rigor/inference/method_dispatcher/rbs_dispatch/method_lookup.rb" => 0,
      "lib/rigor/inference/method_dispatcher/rbs_dispatch/nested_type_vars.rb" => 0,
      "lib/rigor/inference/method_dispatcher/rbs_dispatch/reach.rb" => 0,
      "lib/rigor/inference/method_dispatcher/rbs_dispatch/receiver_projection.rb" => 0,
      "lib/rigor/inference/method_dispatcher/rbs_dispatch/resolved.rb" => 1,
      "lib/rigor/inference/method_dispatcher/rbs_dispatch/return_translation.rb" => 0,
      "lib/rigor/inference/method_dispatcher/rbs_dispatch/type_var_binding.rb" => 1
    )
  end
end
