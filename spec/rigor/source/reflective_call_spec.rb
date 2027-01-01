# frozen_string_literal: true

require "spec_helper"
require "prism"
require "rigor/source/reflective_call"

RSpec.describe Rigor::Source::ReflectiveCall do
  def last_node(source)
    Prism.parse(source).value.statements.body.last
  end

  def view(source) = described_class.invocation(last_node(source))

  def slice(value) = value.is_a?(Prism::Node) ? value.slice : value

  # The facts a consumer reads, with nodes as their source text.
  def facts(inv)
    return nil if inv.nil?

    { name: inv.method_name, name_node: slice(inv.name_node), offset: inv.argument_offset,
      self: slice(inv.self_node), owner: slice(inv.owner_node), via: inv.via, public_only: inv.public_only,
      arguments: described_class.argument_nodes(inv)&.map(&:slice) }
  end

  describe ".invocation" do
    {
      "o.send(:push, 1)" =>
        { name: :push, name_node: ":push", offset: 1, self: "o", owner: nil, via: :send, public_only: false,
          arguments: ["1"] },
      'send("push", a, b)' =>
        { name: :push, name_node: '"push"', offset: 1, self: :implicit, owner: nil, via: :send, public_only: false,
          arguments: %w[a b] },
      "self.__send__(:x)" =>
        { name: :x, name_node: ":x", offset: 1, self: "self", owner: nil, via: :__send__, public_only: false,
          arguments: [] },
      "K.public_send(:x, 1)" =>
        { name: :x, name_node: ":x", offset: 1, self: "K", owner: nil, via: :public_send, public_only: true,
          arguments: ["1"] },
      # Nested senders unwrap and the innermost governs: the first raises on a private target, the second does not.
      "o.send(:public_send, :priv, 1)" =>
        { name: :priv, name_node: ":priv", offset: 2, self: "o", owner: nil, via: :public_send, public_only: true,
          arguments: ["1"] },
      "o.public_send(:send, :priv)" =>
        { name: :priv, name_node: ":priv", offset: 2, self: "o", owner: nil, via: :send, public_only: false,
          arguments: [] },
      # A name no literal fixes is nil, never a decline.
      "o.send(name, 1)" =>
        { name: nil, name_node: "name", offset: 1, self: "o", owner: nil, via: :send, public_only: false,
          arguments: ["1"] },
      "o.send(\"\#{m}_x\", 1)" =>
        { name: nil, name_node: "\"\#{m}_x\"", offset: 1, self: "o", owner: nil, via: :send, public_only: false,
          arguments: ["1"] },
      # A splat hides where the selector ends.
      "o.send(*args)" =>
        { name: nil, name_node: nil, offset: nil, self: "o", owner: nil, via: :send, public_only: false,
          arguments: nil },
      "o.send(:send, *args)" =>
        { name: nil, name_node: nil, offset: nil, self: "o", owner: nil, via: :send, public_only: false,
          arguments: nil },
      # `send(:send)` sends `send` with nothing after it.
      "o.send(:send)" =>
        { name: :send, name_node: ":send", offset: 1, self: "o", owner: nil, via: :send, public_only: false,
          arguments: [] },
      "r.method(:m).call(1)" =>
        { name: :m, name_node: ":m", offset: 0, self: "r", owner: nil, via: :method, public_only: false,
          arguments: ["1"] },
      "method(:m).(1)" =>
        { name: :m, name_node: ":m", offset: 0, self: :implicit, owner: nil, via: :method, public_only: false,
          arguments: ["1"] },
      "r.public_method(:m)[1]" =>
        { name: :m, name_node: ":m", offset: 0, self: "r", owner: nil, via: :public_method, public_only: true,
          arguments: ["1"] },
      "r.singleton_method(:m) === 1" =>
        { name: :m, name_node: ":m", offset: 0, self: "r", owner: nil, via: :singleton_method, public_only: false,
          arguments: ["1"] },
      "M.instance_method(:m).bind_call(o, 1)" =>
        { name: :m, name_node: ":m", offset: 1, self: "o", owner: "M", via: :instance_method, public_only: false,
          arguments: ["1"] },
      "instance_method(:m).bind(o).call(1)" =>
        { name: :m, name_node: ":m", offset: 0, self: "o", owner: :implicit, via: :instance_method,
          public_only: false, arguments: ["1"] },
      "M.public_instance_method(:m).bind_call(*xs)" =>
        { name: :m, name_node: ":m", offset: nil, self: nil, owner: "M", via: :public_instance_method,
          public_only: true, arguments: nil },
      "M.instance_method(:m).bind(*xs).call" =>
        { name: :m, name_node: ":m", offset: 0, self: nil, owner: "M", via: :instance_method, public_only: false,
          arguments: [] },
      "r.method(name).call" =>
        { name: nil, name_node: "name", offset: 0, self: "r", owner: nil, via: :method, public_only: false,
          arguments: [] },
      # A handle that names a sender unwraps through the call's own arguments.
      "r.method(:send).call(:push, 1)" =>
        { name: :push, name_node: ":push", offset: 1, self: "r", owner: nil, via: :send, public_only: false,
          arguments: ["1"] },
      # With nothing to unwrap, the handle calls `send` itself.
      "r.method(:send).call" =>
        { name: :send, name_node: ":send", offset: 0, self: "r", owner: nil, via: :method, public_only: false,
          arguments: [] }
    }.each do |source, expected|
      it "reads #{source}" do
        expect(facts(view(source))).to eq(expected)
      end
    end

    [
      "o.push(1)", "send", "o.send", "a.call(1)", "proc.call", "r.method.call", "r.method(:m) { }.call",
      "r.method(:m, 1).call", "C.instance_method(:m).bind(o, x).call", "r.method(:m).curry.call(1)",
      "r.method(:m).unbind.bind(o).call",
      "M.instance_method(:m).call(1)", "r.method(:m).bind_call(o)", "M.instance_method(:m).bind_call", "1 + 2"
    ].each do |source|
      it "reads #{source} as no reflective invocation" do
        expect(view(source)).to be_nil
      end
    end

    it "keeps the tree's own nodes: the node, the name operand, the arguments and the block" do
      call = last_node("o.send(:push, x) { }")
      inv = described_class.invocation(call)
      arguments = call.arguments.arguments
      expect(inv.node).to equal(call)
      expect(inv.name_node).to equal(arguments[0])
      expect(described_class.argument_nodes(inv).first).to equal(arguments[1])
      expect(inv.block_node).to equal(call.block)
      expect(inv.self_node).to equal(call.receiver)
    end

    it "reads a String name with invalid bytes as no name, without raising" do
      expect(facts(view('o.send("\xff", 1)'))).to include(name: nil, name_node: '"\xff"', offset: 1)
    end
  end

  describe ".block_pass" do
    def block_view(source) = described_class.block_pass(last_node(source))

    it "reads &:m as a call whose first yielded value is self" do
      call = last_node("xs.map(&:to_s)")
      inv = described_class.block_pass(call)
      expect(inv.node).to equal(call.block)
      expect(facts(inv)).to eq(name: :to_s, name_node: ":to_s", offset: :yielded_after_self, self: :yielded,
                               owner: nil, via: :symbol_block, public_only: true, arguments: nil)
    end

    it "reads &r.method(:m) as a call on r with every yielded value an argument" do
      expect(facts(block_view("xs.each(&r.method(:puts))")))
        .to eq(name: :puts, name_node: ":puts", offset: :yielded, self: "r", owner: nil, via: :method,
               public_only: false, arguments: nil)
    end

    it "reads &method(:m) with an implicit receiver" do
      expect(facts(block_view("xs.each(&method(:puts))"))).to include(self: :implicit, name: :puts)
    end

    %w[xs.each(&blk) xs.each(&) xs.each(&M.instance_method(:m)) xs.each { } xs.each].each do |source|
      it "reads #{source} as no block-pass invocation" do
        expect(block_view(source)).to be_nil
      end
    end
  end

  describe ".sent_literal_name" do
    {
      "o.send(:r=, 1)" => :r=, 'o.public_send("r=", 1)' => :r=, "o.__send__(:r)" => :r,
      "o.send(:send, :r=, 1)" => :send, "o.send(name, 1)" => nil, "o.send" => nil, "o.r = 1" => nil,
      "o.tap(:r=)" => nil
    }.each do |source, expected|
      it "names #{source} #{expected.inspect}" do
        expect(described_class.sent_literal_name(last_node(source))).to eq(expected)
      end
    end
  end

  describe ".reaches_by_name?" do
    {
      "o.send(:m)" => true, "public_send(name)" => true, "o.method(:m)" => true, "M.instance_method(:m)" => true,
      "eval(code)" => true, "binding" => true, "o.instance_variable_get(:@a)" => true,
      "o.instance_variable_set(:@a, 1)" => true, "M.const_set(:A, 1)" => true, "M.remove_const(:A)" => true,
      "o.define_singleton_method(:m) { 1 }" => true, "o.enum_for(:m)" => true, "o.to_enum(name)" => true,
      "b.local_variable_set(:a, 1)" => true, "o.push(:m)" => false,
      "o.respond_to?(:m)" => false,
      "xs.map(&:m)" => false, "A" => false
    }.each do |source, expected|
      it "answers #{expected} for #{source}" do
        expect(described_class.reaches_by_name?(last_node(source))).to be(expected)
      end
    end
  end

  describe ".called_name" do
    {
      "o.push(1)" => :push, "o.send(:push, 1)" => :push, 'send("x")' => :x, "o.send(:public_send, :y)" => :y,
      "o.send(name)" => nil, "o.send(*xs)" => nil, "o.send" => :send, "r.method(:m).call" => :m,
      "M.instance_method(:m).bind_call(o)" => :m, "proc.call" => :call, "r.method(:send).call(:z)" => :z
    }.each do |source, expected|
      it "names #{source} #{expected.inspect}" do
        expect(described_class.called_name(last_node(source))).to eq(expected)
      end
    end

    it "names a block-pass through its BlockArgumentNode" do
      expect(described_class.called_name(last_node("xs.map(&:to_s)").block)).to eq(:to_s)
      expect(described_class.called_name(last_node("xs.map(&r.method(:f))").block)).to eq(:f)
      expect(described_class.called_name(last_node("xs.map(&blk)").block)).to be_nil
    end

    # WD1's cost: one frozen-Set lookup on a non-reflective node. Measured over a thousand calls, so a stray object
    # from `GC.stat` itself does not read as the view's.
    it "allocates nothing on a non-reflective call" do
      call = last_node("o.push(1)")
      described_class.called_name(call)
      described_class.invocation(call)
      before = GC.stat(:total_allocated_objects)
      1000.times do
        described_class.called_name(call)
        described_class.invocation(call)
      end
      expect(GC.stat(:total_allocated_objects) - before).to be < 10
    end
  end

  describe ".may_name?" do
    {
      ["o.send(:push)", :push] => true, ["o.send(:push)", :pop] => false,
      ["o.send(name)", :push] => true, ["o.send(*xs)", :push] => true,
      ["o.send(\"\#{m}_x\")", :a_x] => true, ["o.send(\"\#{m}_x\")", :push] => false,
      ["o.send(:\"x_\#{m}\")", :x_y] => true, ["o.send(:\"x_\#{m}\")", :y_x] => false,
      # The pattern could spell `send`, which would forward to the next argument.
      ["o.send(\"\#{m}send\", :push)", :push] => true, ["o.send(\"\#{m}send\")", :push] => false,
      ['o.send("\xff")', :push] => false,
      # A fragment with invalid bytes is compared as bytes, not raised on.
      ["o.send(\"\\xff\#{x}\")", :push] => false, ["o.send(\"\\xff\#{x}\")", :ÿ] => false
    }.each do |(source, name), expected|
      it "answers #{expected} for #{source} and #{name.inspect}" do
        expect(described_class.may_name?(view(source), name)).to be(expected)
      end
    end
  end

  # WD2.4: an Invocation handed where a call is expected must not half-correspond to one.
  it "shares no member name with a Prism::CallNode reader" do
    expect(described_class::Invocation.members & Prism::CallNode.instance_methods).to eq([])
  end

  # WD2.7: a consumer cannot import the view's own spelling sets.
  it "keeps the sender, reader, invoker and binder sets private" do
    private_sets = %i[SENDERS PUBLIC_SENDERS BOUND_READERS UNBOUND_READERS PUBLIC_READERS INVOKERS BINDERS]
    expect(described_class.constants & private_sets).to eq([])
    expect { described_class::SENDERS }.to raise_error(NameError, /private constant/)
  end

  # WD2.1: the view is syntax-only. Lexical over the seam's AST, so a mention in a comment does not count.
  it "references no Inference, Scope, Type, Reflection or Environment constant" do
    path = File.expand_path("../../../lib/rigor/source/reflective_call.rb", __dir__)
    forbidden = %i[Inference Scope Type Reflection Environment]
    found = []
    Rigor::Source::NodeWalker.each(Prism.parse_file(path).value) do |node|
      found << node.name if node.is_a?(Prism::ConstantReadNode) && forbidden.include?(node.name)
      found << node.name if node.is_a?(Prism::ConstantPathNode) && forbidden.include?(node.name)
    end
    expect(found).to eq([])
    expect(File.read(path)).to include("module ReflectiveCall")
  end

  describe Rigor::Source::ReflectiveCall::Spellings do
    # Where a role's member lives in core Ruby 4.0.5.
    def defined_somewhere?(name)
      [Kernel, BasicObject, Module, Binding].any? do |owner|
        owner.method_defined?(name) || owner.private_method_defined?(name)
      end
    end

    it "lists only frozen Symbol Sets" do
      expect(described_class::ROLES).not_to be_empty
      described_class::ROLES.each_value do |set|
        expect(set).to be_a(Set).and(be_frozen)
        expect(set).to all(be_a(Symbol))
      end
    end

    it "names only methods core Ruby defines" do
      undefined = described_class::ROLES.values.flat_map(&:to_a).uniq.reject { defined_somewhere?(it) }
      expect(undefined).to eq([])
    end

    it "builds the block-evaluator role from its two halves" do
      expect(described_class::BLOCK_EVALUATORS)
        .to eq(described_class::INSTANCE_EVALUATORS | described_class::MODULE_EVALUATORS)
      expect(described_class::INSTANCE_EVALUATORS & described_class::MODULE_EVALUATORS).to be_empty
    end
  end
end
