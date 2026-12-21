# frozen_string_literal: true

require "prism"

RSpec.describe Rigor::Inference::DefReturnTyper do
  def parse_def(source)
    Prism.parse(source).value.statements.body.first
  end

  let(:scope_index) { {} }
  let(:empty_scope) { Rigor::Scope.empty }

  describe ".body_last_expression" do
    it "returns the last statement of a StatementsNode body" do
      def_node = parse_def("def foo; 1; 2; end")
      last = described_class.body_last_expression(def_node.body)
      expect(last).to be_a(Prism::IntegerNode)
      expect(last.value).to eq(2)
    end
  end

  describe ".call" do
    it "returns the nil type for an empty body (#3906)" do
      def_node = parse_def("def foo; end")
      expect(described_class.call(def_node, scope_index)).to eq(Rigor::Type::Combinator.constant_of(nil))
    end

    it "returns nil when no scope is found for the last expression" do
      def_node = parse_def("def foo; x = 1; end")
      expect(described_class.call(def_node, scope_index)).to be_nil
    end

    it "returns nil when scope.type_of raises (fail-soft)" do
      def_node = parse_def("def foo; unknown_method; end")
      result = described_class.call(def_node, scope_index)
      expect(result).to be_nil
    end

    it "returns the inferred type for a simple method body" do
      def_node = parse_def("def foo; 1; end")
      int_type = Rigor::Type::Combinator.constant_of(1)
      scope = instance_double(Rigor::Scope, type_of: int_type)
      indexed = { def_node.body => scope }
      expect(described_class.call(def_node, indexed)).to eq(int_type)
    end

    # Issue #2410 — the body's value alone would be a narrower, wrong contract.
    it "returns nil when a def-level rescue arm cannot be typed" do
      def_node = parse_def("def foo; 1; rescue; bar; end")
      body_scope = instance_double(Rigor::Scope, type_of: Rigor::Type::Combinator.constant_of(1))
      arm_scope = instance_double(Rigor::Scope)
      allow(arm_scope).to receive(:type_of).and_raise(StandardError)
      arm_value = def_node.body.rescue_clause.statements.body.last
      indexed = { def_node.body.statements.body.last => body_scope, arm_value => arm_scope }
      expect(described_class.call(def_node, indexed)).to be_nil
    end

    it "unions the last expression with explicit return values" do
      def_node = parse_def("def foo; return 1; 2; end")
      last_expr = described_class.body_last_expression(def_node.body)
      int_type = Rigor::Type::Combinator.constant_of(1)
      scope = instance_double(Rigor::Scope, type_of: int_type)
      return_node = def_node.body.body.first
      indexed = { last_expr => scope, return_node => scope }
      expected = Rigor::Type::Combinator.union(int_type, int_type)
      expect(described_class.call(def_node, indexed)).to eq(expected)
    end
  end

  describe "return barriers" do
    # A bare `return` types as `nil` without a scope, so the count of collected types is the count of `return`s the
    # walk credited to the method.
    def collected_returns(source)
      out = []
      described_class.collect_return_types(parse_def(source).body, scope_index, out)
      out
    end

    # The method's inferred return type, read with every node's scope from an indexed program.
    def indexed_returns(source, name)
      root = Prism.parse(source).value
      index = Rigor::Inference::ScopeIndexer.index(root, default_scope: empty_scope)
      def_node = Rigor::Source::NodeWalker.enum_for(:each, root).find { |n| n.is_a?(Prism::DefNode) && n.name.to_s == name }
      described_class.call(def_node, index).describe
    end

    # Issue #3906 — an empty primary path beside rescue/else/ensure arms reaches `empty_primary_type`,
    # which a plain `def foo; end` never does: the nil primary unions with the arm types.
    it "types an empty primary path beside rescue and ensure arms" do
      expect(indexed_returns("def m\nrescue\n  1\nend\n", "m")).to eq("1?")
      expect(indexed_returns("def m\nrescue\n  2\nelse\nend\n", "m")).to eq("2?")
      expect(indexed_returns("def m\nrescue\nend\n", "m")).to eq("nil")
      expect(indexed_returns("def m\nensure\nend\n", "m")).to eq("nil")
    end

    # An empty rescue arm types nil without any scope to read, so a sparse index answers the nil
    # type here exactly as for `def foo; end`; a typed arm under the same index stays untyped.
    it "types an empty rescue arm as nil under a sparse index" do
      def_node = parse_def("def m\nrescue\nend\n")

      expect(described_class.call(def_node, {})).to eq(Rigor::Type::Combinator.constant_of(nil))
      expect(described_class.call(parse_def("def m\nrescue\n  1\nend\n"), {})).to be_nil
    end

    it "does not recurse into a lambda literal (the inner return has no scope, so nothing is collected)" do
      source = <<~RUBY
        def outer
          inner = -> { return 1 }
          return 2
        end
      RUBY
      expect(collected_returns(source).size).to eq(0)
    end

    # Issue #1382 — a block `return` exits the enclosing method (control-flow-analysis.md § "Non-local exits").
    it "credits a `return` inside an ordinary block to the method" do
      expect(collected_returns("def m; [1].each { return }; 2; end").size).to eq(1)
    end

    it "credits a `return` inside a `proc` block, which only widens the type" do
      expect(collected_returns("def m; proc { return }; 2; end").size).to eq(1)
    end

    it "credits a `return` in a block nested inside another block" do
      expect(collected_returns("def m; [1].each { |x| [x].map { return } }; 2; end").size).to eq(1)
    end

    [
      "-> { return }",
      "lambda { return }",
      "define_method(:x) { return }",
      "self.define_method(:x) { return }",
      "define_singleton_method(:x) { return }",
      "public_send(:lambda) { return }",
      "Kernel.lambda { return }",
      "klass.define_method(:x) { return }",
      "self.class.define_method(:x) { return }",
      "mod.define_singleton_method(:x) { return }",
      "klass.__send__(:define_method, :x) { return }",
      "def inner; return; end"
    ].each do |barrier|
      it "does not credit a `return` inside `#{barrier}`" do
        expect(collected_returns("def m; #{barrier}; 2; end")).to be_empty
      end
    end

    # Issue #3081 — through `send`, the block is a barrier only where the scope shows `Kernel#send`.
    it "does not credit a `return` inside `send(:define_method, :x) { return }` on the genuine `send`" do
      expect(indexed_returns("def m; send(:define_method, :x) { return }; 2; end", "m")).to eq("2")
    end

    it "credits a `return` inside `send(:lambda) { return nil }` on a class's own `send`" do
      source = "class Runner\n  def send(_name) = yield\n  def f\n    send(:lambda) { return nil }\n    1\n  end\nend\n"
      expect(indexed_returns(source, "f")).to eq("1?")
    end

    it "credits a `return` inside `send(:define_method, :x) { return }` without a scope for the call" do
      expect(collected_returns("def m; send(:define_method, :x) { return }; 2; end").size).to eq(1)
    end

    it "credits a `return` inside a `lambda` block on a receiver that is not `Kernel`" do
      expect(collected_returns("def m(obj); obj.lambda { return }; 2; end").size).to eq(1)
    end

    it "still credits a `return` in a barrier call's arguments" do
      expect(collected_returns("def m(f); define_method(f ? :x : (return)) { 1 }; 2; end").size).to eq(1)
    end
  end

  describe "private helpers" do
    describe ".union_with_explicit_returns" do
      it "returns the last_type when there are no explicit returns" do
        body = parse_def("def foo; 1; end").body
        result = described_class.union_with_explicit_returns(body, :int_type, scope_index)
        expect(result).to eq(:int_type)
      end

      it "unions last_type with collected return types" do
        source = <<~RUBY
          def foo
            return 1
            2
          end
        RUBY
        body = parse_def(source).body
        return_node = body.body.first
        ret_type = Rigor::Type::Combinator.constant_of(1)
        return_scope = instance_double(Rigor::Scope, type_of: ret_type)
        last_type = Rigor::Type::Combinator.constant_of(2)
        indexed = { return_node => return_scope }
        result = described_class.union_with_explicit_returns(body, last_type, indexed)
        expect(result).to eq(Rigor::Type::Combinator.union(last_type, ret_type))
      end
    end

    describe ".collect_return_types" do
      it "collects the type of a single-value return" do
        source = "def foo; return 1; end"
        body = parse_def(source).body
        ret_type = Rigor::Type::Combinator.constant_of(1)
        scope = instance_double(Rigor::Scope, type_of: ret_type)
        return_node = body.body.first
        indexed = { return_node => scope }
        out = []
        described_class.collect_return_types(body, indexed, out)
        expect(out.size).to eq(1)
        expect(out.first).to eq(ret_type)
      end

      it "collects nil for bare 'return'" do
        source = "def foo; return; end"
        body = parse_def(source).body
        out = []
        described_class.collect_return_types(body, scope_index, out)
        expect(out.size).to eq(1)
        expect(out.first).to be_a(Rigor::Type::Constant)
        expect(out.first.value).to be_nil
      end
    end

    describe ".body_last_expression" do
      it "extracts the last statement from a StatementsNode" do
        body = parse_def("def foo; 1; 2; end").body
        result = described_class.body_last_expression(body)
        expect(result).to be_a(Prism::IntegerNode)
        expect(result.value).to eq(2)
      end

      it "recurses through a BeginNode body to its inner last statement" do
        # The inline def-rescue form parses with a BeginNode *body* directly (an explicit `begin…end` nests under a
        # StatementsNode instead), so this is what exercises the recursive `Prism::BeginNode` arm — and the exact-value
        # assertion pins the unwrap rather than merely non-nil.
        body = parse_def("def foo; 1; rescue; 2; end").body
        expect(body).to be_a(Prism::BeginNode)
        result = described_class.body_last_expression(body)
        expect(result).to be_a(Prism::IntegerNode)
        expect(result.value).to eq(1)
      end
    end

    describe ".safe_type_of" do
      it "returns the type when scope.type_of succeeds" do
        scope = instance_double(Rigor::Scope, type_of: :some_type)
        node = instance_double(Prism::Node)
        expect(described_class.safe_type_of(scope, node)).to eq(:some_type)
      end

      it "returns nil when scope.type_of raises" do
        scope = instance_double(Rigor::Scope)
        allow(scope).to receive(:type_of).and_raise(StandardError)
        node = instance_double(Prism::Node)
        expect(described_class.safe_type_of(scope, node)).to be_nil
      end
    end

    describe ".type_return_node" do
      it "adds nil constant for bare 'return' (no arguments)" do
        source = "def foo; return; 1; end"
        def_node = parse_def(source)
        return_node = def_node.body.body.first
        out = []
        described_class.type_return_node(return_node, scope_index, out)
        expect(out.size).to eq(1)
        expect(out.first).to be_a(Rigor::Type::Constant)
        expect(out.first.value).to be_nil
      end
    end
  end

  # Issue #3773 S2 — a signature keeps the `nil` of a lookup's own answer, not of a value computed from one.
  describe "the marks a signature keeps the miss of" do
    it "keeps a lookup's and no other cause" do
      expect(described_class.lookup_mark?(Rigor::Inference::OptimisticOrigin::IMPLICITLY_RETURNS_NIL)).to be(true)
      expect(described_class.lookup_mark?(Rigor::Inference::OptimisticOrigin::PLUGIN_NIL_FREE)).to be(false)
      expect(described_class.lookup_mark?(Rigor::Inference::OptimisticOrigin::DERIVED)).to be(false)
      expect(described_class.lookup_mark?(nil)).to be(false)
    end

    def signature_return(source)
      root = Prism.parse(source).value
      index = Rigor::Inference::ScopeIndexer.index(root, default_scope: empty_scope)
      def_node = root.statements.body.find { |node| node.is_a?(Prism::DefNode) }
      described_class.call(def_node, index, keep_lookup_nil: true).describe
    end

    it "adds the nil to a lookup returned through its binding (the control)" do
      expect(signature_return("def m\n  x = ARGV.first\n  x\nend\n")).to eq("String?")
    end

    # #3773 S5, review round 1 of #4026: a guard a miss fails proves the binding, so the signature adds no `nil`;
    # that holds for a binding whose miss answer is unknown too, which a guard proves as before S5. A guard a miss
    # passes keeps the lookup's `nil`, which Ruby does return there.
    {
      "a truthiness guard" => ["x = ARGV.first\n  return \"\" unless x", "\"\" | String"],
      "a guard a miss passes" => ["x = ARGV.first\n  return \"\" if x == \"a\"", "\"\" | String | nil"],
      "a block-written lookup, then a truthiness guard" =>
        ["x = ARGV.first\n  [1, 2].each { x = ARGV.last }\n  return \"\" unless x", "\"\" | String"],
      "a block-written lookup, then a nil? guard" =>
        ["x = ARGV.first\n  [1, 2].each { x = ARGV.last }\n  return \"\" if x.nil?", "\"\" | String"],
      "an || of two lookups" => ["x = ARGV.first || ARGV.last\n  return \"\" unless x", "\"\" | String"],
      "a ternary of two lookups" => ["x = c ? ARGV.first : ARGV.last\n  return \"\" unless x", "\"\" | String"],
      "a conditional block write, then a nil? guard" =>
        ["x = ARGV.first\n  ARGV.each { |s| x = ARGV.last if s.empty? }\n  return \"\" if x.nil?", "\"\" | String"]
    }.each do |label, (body, expected)|
      it "types #{label} as #{expected}" do
        expect(signature_return("def m(c)\n  #{body}\n  x\nend\n")).to eq(expected)
      end
    end

    # Review round 2 of #4026: nor in the body of any clause that cannot narrow its subject.
    {
      "literals" => "when \"a\", \"b\" then x",
      "a splatted list" => "when *VALID then x",
      "a String local" => "when expected then x",
      "a frozen literal" => "when \"a\".freeze then x"
    }.each do |label, clause|
      it "adds no nil in the body of a when of #{label}" do
        source = "VALID = %w[a b].freeze\ndef m\n  x = ARGV.first\n  expected = ARGV.last.to_s\n  case x\n  " \
                 "#{clause}\n  else \"\"\n  end\nend\n"
        expect(signature_return(source)).to eq("\"\" | String")
      end
    end

    # Review rounds 3 and 4 of #4026 (S1 and S2): no spurious `nil` past `when nil, ""`, custom `===`, or in the body
    # of `when 0, 1`.
    it "adds no nil past when nil, \"\" or custom ===, nor in the body of when 0, 1" do
      when_nil = "def m\n  x = ARGV.first\n  case x\n  when nil, \"\" then \"none\"\n  else x\n  end\nend\n"
      expect(signature_return(when_nil)).to eq("\"none\" | String")

      when_int = "def m\n  x = ARGV.map(&:size).first\n  case x\n  when 0, 1 then x\n  else 2\n  end\nend\n"
      expect(signature_return(when_int)).to eq("0 | 1 | 2")

      custom_eq = <<~RUBY
        class Blank
          def self.===(v) = v.nil?
        end
        def m
          x = ARGV.first
          return "none" if Blank === x
          x
        end
      RUBY
      expect(signature_return(custom_eq)).to eq("\"none\" | String")
    end

    # Review round 1 of #3817 (finding 2): a literal destructure marks each slot with its own element's cause.
    it "keeps a lookup slot's nil and adds none to a derived slot of the same literal destructure" do
      expect(signature_return("def m\n  a, b = ARGV.first, ARGV.first.to_s\n  a\nend\n")).to eq("String?")
      expect(signature_return("def m\n  a, b = ARGV.first, ARGV.first.to_s\n  b\nend\n")).to eq("String")
      expect(signature_return("def m\n  a, b = ARGV.first, [ARGV.first, 1].size\n  a\nend\n")).to eq("String?")
    end

    {
      "a conditional's arm" => ["def m(c)\n  x = c ? ARGV.first : \"d\"\n  x\nend\n", "\"d\" | String"],
      "a tuple" => ["def m\n  pair = [ARGV.first, 1]\n  pair\nend\n", "[String, 1]"],
      "a destructure of a call's answer" => ["def m\n  a, b = [ARGV.first, 1].freeze\n  a\nend\n", "String"]
    }.each do |label, (source, expected)|
      it "adds no nil to a value derived from a lookup through #{label}" do
        expect(signature_return(source)).to eq(expected)
      end
    end
  end
end
