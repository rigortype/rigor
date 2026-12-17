# frozen_string_literal: true

require "spec_helper"
require "prism"
require "tmpdir"

RSpec.describe Rigor::Inference::ExpressionTyper do
  let(:scope) { Rigor::Scope.empty }

  def parse_expression(source, scopes: [])
    Prism.parse(source, scopes: scopes).value.statements.body.first
  end

  describe "literal nodes" do
    it "types integer literals as Constant<Integer> and erases to the RBS literal form" do
      type = scope.type_of(parse_expression("42"))
      expect(type.describe).to eq("42")
      expect(type.erase_to_rbs).to eq("42")
    end

    it "types float literals as Constant<Float> and widens at erasure (RBS has no Float literal)" do
      type = scope.type_of(parse_expression("2.5"))
      expect(type.describe).to eq("2.5")
      expect(type.erase_to_rbs).to eq("Float")
    end

    it "types string literals as Constant<String> and erases to the RBS literal form" do
      type = scope.type_of(parse_expression('"hi"'))
      expect(type.describe).to eq('"hi"')
      expect(type.erase_to_rbs).to eq('"hi"')
    end

    it "types symbol literals as Constant<Symbol> and erases to the RBS literal form" do
      type = scope.type_of(parse_expression(":foo"))
      expect(type.describe).to eq(":foo")
      expect(type.erase_to_rbs).to eq(":foo")
    end

    it "types true/false/nil as their constant carriers" do
      expect(scope.type_of(parse_expression("true")).describe).to eq("true")
      expect(scope.type_of(parse_expression("false")).describe).to eq("false")
      expect(scope.type_of(parse_expression("nil")).describe).to eq("nil")
    end

    it "types __FILE__ as `non-empty-string` (erases to String)" do
      type = scope.type_of(parse_expression("__FILE__"))
      expect(type.describe).to eq("non-empty-string")
      expect(type.erase_to_rbs).to eq("String")
    end

    it "types __LINE__ as `positive-int` (erases to Integer)" do
      type = scope.type_of(parse_expression("__LINE__"))
      expect(type.describe).to eq("positive-int")
      expect(type.erase_to_rbs).to eq("Integer")
    end

    it "types backtick xstrings as Nominal[String]" do
      expect(scope.type_of(parse_expression("`echo hi`")).erase_to_rbs).to eq("String")
    end

    it "types %x{...} xstrings as Nominal[String]" do
      expect(scope.type_of(parse_expression("%x{echo hi}")).erase_to_rbs).to eq("String")
    end

    it "types interpolated %x{} xstrings as Nominal[String]" do
      source = "%x{echo \#{1}}"
      expect(scope.type_of(parse_expression(source)).erase_to_rbs).to eq("String")
    end

    it "types END { } (PostExecutionNode) as nil" do
      expect(scope.type_of(parse_expression("END { 1 }")).describe).to eq("nil")
    end

    it "passes through ImplicitNode (shorthand hash value)" do
      hash_node = parse_expression("{ y: }", scopes: [[:y]])
      implicit = hash_node.elements.first.value
      bound = scope.with_local(:y, Rigor::Type::Combinator.constant_of(7))
      expect(bound.type_of(implicit).describe).to eq("7")
    end
  end

  describe "local variables" do
    it "fails soft to Dynamic[Top] for unbound reads" do
      node = parse_expression("x", scopes: [[:x]])
      type = scope.type_of(node)
      expect(type).to equal(Rigor::Type::Combinator.untyped)
    end

    it "looks up bound locals" do
      bound = scope.with_local(:x, Rigor::Type::Combinator.constant_of(1))
      node = parse_expression("x", scopes: [[:x]])
      type = bound.type_of(node)
      expect(type.describe).to eq("1")
    end

    it "types a write expression as the value's type" do
      type = scope.type_of(parse_expression("y = 7"))
      expect(type.describe).to eq("7")
    end

    it "does not mutate the receiver scope on a write expression" do
      _ = scope.type_of(parse_expression("y = 7"))
      expect(scope.local(:y)).to be_nil
    end

    it "types `it` (Ruby 3.4) as the binding installed under :it" do
      bound = scope.with_local(:it, Rigor::Type::Combinator.constant_of(42))
      it_read = Prism.parse("[1].each { it }").value.statements.body.first.block.body.body.first
      expect(it_read).to be_a(Prism::ItLocalVariableReadNode)
      expect(bound.type_of(it_read).describe).to eq("42")
    end

    it "fails soft on unbound `it` to Dynamic[Top]" do
      it_read = Prism.parse("[1].each { it }").value.statements.body.first.block.body.body.first
      expect(scope.type_of(it_read)).to equal(Rigor::Type::Combinator.untyped)
    end
  end

  describe "regex back-references and `defined?`" do
    let(:string_or_nil) do
      Rigor::Type::Combinator.union(
        Rigor::Type::Combinator.nominal_of("String"),
        Rigor::Type::Combinator.constant_of(nil)
      )
    end

    it "types `defined?(expr)` as String | nil" do
      type = scope.type_of(parse_expression("defined?(y)"))
      expect(type).to eq(string_or_nil)
    end

    it "types numbered references ($1, $2, ...) as String | nil" do
      type = scope.type_of(parse_expression("$1"))
      expect(type).to eq(string_or_nil)
    end

    it "types back-references ($&, $+, ...) as String | nil" do
      type = scope.type_of(parse_expression("$&"))
      expect(type).to eq(string_or_nil)
    end
  end

  describe "pattern-matching expressions" do
    it "types `expr in pattern` as a true/false union" do
      type = scope.type_of(parse_expression("x in Integer", scopes: [[:x]]))
      expect(type).to be_a(Rigor::Type::Union)
      expect(type.members).to contain_exactly(
        Rigor::Type::Combinator.constant_of(true),
        Rigor::Type::Combinator.constant_of(false)
      )
    end

    it "types `expr => pattern` as Constant[nil]" do
      type = scope.type_of(parse_expression("x => Integer", scopes: [[:x]]))
      expect(type).to eq(Rigor::Type::Combinator.constant_of(nil))
    end
  end

  describe "shallow array literals" do
    it "types empty arrays as the empty Tuple[] carrier (v0.0.6)" do
      # `[]` resolves to `Tuple[]` so the per-element block fold
      # can concatenate across all-empty positions like
      # `[1, 2].flat_map { |_| [] }`. The empty tuple erases to
      # the RBS tuple form `[]` (a valid RBS literal for the
      # empty-tuple type); use `Tuple#describe` rather than the
      # erasure form for round-trip checks.
      type = scope.type_of(parse_expression("[]"))
      expect(type).to be_a(Rigor::Type::Tuple)
      expect(type.elements).to eq([])
    end

    it "types non-empty arrays as Tuple[T1, T2, ...] (Slice 5 phase 1)" do
      type = scope.type_of(parse_expression('[1, "hi", :foo]'))
      expect(type).to be_a(Rigor::Type::Tuple)
      expect(type.elements).to eq(
        [
          Rigor::Type::Combinator.constant_of(1),
          Rigor::Type::Combinator.constant_of("hi"),
          Rigor::Type::Combinator.constant_of(:foo)
        ]
      )
    end

    it "falls back to Nominal[Array, [Elem]] when an element is splatted" do
      array_int = Rigor::Type::Combinator.nominal_of(
        Array,
        type_args: [Rigor::Type::Combinator.nominal_of(Integer)]
      )
      bound = scope.with_local(:xs, array_int)
      type = bound.type_of(parse_expression("[*xs, 1]", scopes: [[:xs]]))
      expect(type).to be_a(Rigor::Type::Nominal)
      expect(type.class_name).to eq("Array")
      expect(type.type_args.size).to eq(1)
    end
  end

  describe "LHS-only target nodes (non-value positions)" do
    # `*TargetNode` kinds appear only on the left of destructuring assignments, in pattern bodies, or as inner slots of
    # block parameters. They have no value to extract; the typer recognises them so the coverage scanner / `--explain`
    # stream stops counting them as fail-soft fallbacks. Binding the inner names back into the scope is
    # `StatementEvaluator` / `MultiTargetBinder` / `BlockParameterBinder`'s concern, never `type_of`'s.
    def find_first(node, klass)
      return node if node.is_a?(klass)
      return nil unless node.respond_to?(:compact_child_nodes)

      node.compact_child_nodes.each do |child|
        found = find_first(child, klass)
        return found if found
      end
      nil
    end

    {
      Prism::MultiTargetNode => "a, (b, c) = 1, [2, 3]",
      Prism::InstanceVariableTargetNode => "@a, @b = 1, 2",
      Prism::ClassVariableTargetNode => "@@a, @@b = 1, 2",
      Prism::GlobalVariableTargetNode => "$a, $b = 1, 2",
      Prism::ConstantTargetNode => "A, B = 1, 2",
      Prism::ConstantPathTargetNode => "M::A, M::B = 1, 2",
      Prism::CallTargetNode => "x.a, x.b = 1, 2",
      Prism::IndexTargetNode => "h[:a], h[:b] = 1, 2"
    }.each do |node_class, source|
      it "types Prism::#{node_class.name.split('::').last} as Dynamic[Top] without recording a fallback" do
        program = Prism.parse(source).value
        target = find_first(program, node_class)
        expect(target).not_to be_nil, "expected to find a #{node_class} in #{source.inspect}"

        tracer = Rigor::Inference::FallbackTracer.new
        type = scope.type_of(target, tracer: tracer)

        expect(type).to equal(Rigor::Type::Combinator.untyped)
        expect(tracer).to be_empty
      end
    end
  end

  describe "fail-soft policy" do
    it "returns Dynamic[Top] for unrecognised nodes" do
      type = scope.type_of(parse_expression("foo()"))
      expect(type).to equal(Rigor::Type::Combinator.untyped)
    end

    it "never raises on supported Ruby surface" do
      %w[
        if true; 1; else; 2; end
        case 1; when Integer; :i; end
        def foo; 1; end
        Class.new
        @ivar
        $g
        ::Module
        1 + 2
      ].each do |source|
        node = parse_expression(source)
        expect { scope.type_of(node) }.not_to raise_error
      end
    end
  end

  describe "purity" do
    it "produces structurally equal results across calls" do
      node = parse_expression("[1, 2, 3]")
      first = scope.type_of(node)
      second = scope.type_of(node)
      expect(first).to eq(second)
    end
  end

  describe "virtual nodes" do
    it "round-trips a TypeNode wrapping a Constant" do
      inner = Rigor::Type::Combinator.constant_of(42)
      type = scope.type_of(Rigor::AST::TypeNode.new(inner))
      expect(type).to eq(inner)
    end

    it "round-trips a TypeNode wrapping a Nominal" do
      inner = Rigor::Type::Combinator.nominal_of(String)
      type = scope.type_of(Rigor::AST::TypeNode.new(inner))
      expect(type).to eq(inner)
    end

    it "round-trips a TypeNode wrapping Dynamic[Top]" do
      inner = Rigor::Type::Combinator.untyped
      type = scope.type_of(Rigor::AST::TypeNode.new(inner))
      expect(type).to equal(inner)
    end

    it "does not wrap or annotate the inner type" do
      inner = Rigor::Type::Combinator.nominal_of(Integer)
      type = scope.type_of(Rigor::AST::TypeNode.new(inner))
      expect(type).not_to be_a(Rigor::Type::Dynamic)
    end

    it "fails soft on an unknown synthetic node" do
      unknown_node_class = Class.new do
        include Rigor::AST::Node

        def initialize
          freeze
        end
      end
      type = scope.type_of(unknown_node_class.new)
      expect(type).to equal(Rigor::Type::Combinator.untyped)
    end
  end

  describe "fallback tracer" do
    let(:tracer) { Rigor::Inference::FallbackTracer.new }

    it "records nothing when no fallback occurs" do
      scope.type_of(parse_expression("42"), tracer: tracer)
      expect(tracer).to be_empty
    end

    it "records a Prism-family fallback for unrecognised Prism nodes" do
      node = parse_expression("foo()")
      type = scope.type_of(node, tracer: tracer)

      expect(type).to equal(Rigor::Type::Combinator.untyped)
      expect(tracer.size).to eq(1)
      event = tracer.events.first
      expect(event.node_class).to eq(node.class)
      expect(event.family).to eq(:prism)
      expect(event.inner_type).to equal(Rigor::Type::Combinator.untyped)
      expect(event.location).not_to be_nil
    end

    it "records a virtual-family fallback for unknown synthetic nodes" do
      unknown_node_class = Class.new do
        include Rigor::AST::Node

        def initialize
          freeze
        end
      end
      type = scope.type_of(unknown_node_class.new, tracer: tracer)

      expect(type).to equal(Rigor::Type::Combinator.untyped)
      expect(tracer.size).to eq(1)
      event = tracer.events.first
      expect(event.family).to eq(:virtual)
      expect(event.location).to be_nil
    end

    it "records nested fallbacks discovered while traversing children" do
      # ArrayNode is recognised in slice 1; its element CallNode is not.
      node = parse_expression("[foo(), 1]")
      scope.type_of(node, tracer: tracer)
      expect(tracer.kinds).to include(Prism::CallNode)
    end

    it "does not change the type returned regardless of tracer presence" do
      node = parse_expression("foo()")
      with_tracer = scope.type_of(node, tracer: tracer)
      without_tracer = scope.type_of(node)
      expect(with_tracer).to eq(without_tracer)
    end

    it "leaves recognised TypeNode synthetic nodes untraced" do
      type_node = Rigor::AST::TypeNode.new(Rigor::Type::Combinator.constant_of(1))
      scope.type_of(type_node, tracer: tracer)
      expect(tracer).to be_empty
    end
  end

  describe "method dispatch (Slice 2)" do
    it "folds Constant Integer + Constant Integer into Constant" do
      type = scope.type_of(parse_expression("1 + 2"))

      expect(type).to be_a(Rigor::Type::Constant)
      expect(type.value).to eq(3)
    end

    it "folds nested arithmetic expressions" do
      type = scope.type_of(parse_expression("(1 + 2) * 3"))

      expect(type.value).to eq(9)
    end

    it "folds string concatenation between Constant Strings" do
      type = scope.type_of(parse_expression('"foo" + "bar"'))

      expect(type.value).to eq("foobar")
    end

    it "folds symbol equality into Constant boolean" do
      type = scope.type_of(parse_expression(":a == :a"))

      expect(type.value).to be(true)
    end

    it "falls back to Dynamic[Top] for calls with no receiver" do
      tracer = Rigor::Inference::FallbackTracer.new
      node = parse_expression("foo()")
      type = scope.type_of(node, tracer: tracer)

      expect(type).to equal(Rigor::Type::Combinator.untyped)
      expect(tracer.kinds).to include(Prism::CallNode)
    end

    it "falls back when neither the constant folder nor RBS knows the method" do
      tracer = Rigor::Inference::FallbackTracer.new
      node = parse_expression("[1, 2].this_method_does_not_exist")
      type = scope.type_of(node, tracer: tracer)

      expect(type).to equal(Rigor::Type::Combinator.untyped)
      expect(tracer.kinds).to include(Prism::CallNode)
    end

    it "treats ArgumentsNode as a non-value position (Dynamic[Top], no fallback)" do
      tracer = Rigor::Inference::FallbackTracer.new
      call_node = parse_expression("foo(1, 2)")
      arguments_node = call_node.arguments

      type = scope.type_of(arguments_node, tracer: tracer)

      expect(type).to equal(Rigor::Type::Combinator.untyped)
      expect(tracer).to be_empty
    end
  end

  describe "method dispatch (Slice 4: RBS-backed)" do
    it "resolves Integer#succ on a Constant receiver via unary fold (v0.0.3 C)" do
      # `1.succ` folds to `Constant[2]`; the RBS-widened `Nominal[Integer]` answer is exercised via non-constant
      # receivers in dispatch_spec.
      type = scope.type_of(parse_expression("1.succ"))

      expect(type).to be_a(Rigor::Type::Constant)
      expect(type.value).to eq(2)
    end

    it "resolves Constant#to_s via unary fold to a Constant[String] (v0.0.3 C)" do
      type = scope.type_of(parse_expression("3.to_s"))

      expect(type).to be_a(Rigor::Type::Constant)
      expect(type.value).to eq("3")
    end

    it "resolves Array#length on a Nominal[Array] receiver" do
      # Returns the precise Tuple length as a Constant rather than the projected Nominal[Integer]; the carrier still
      # erases to Integer.
      type = scope.type_of(parse_expression("[1, 2, 3].length"))

      expect(type).to eq(Rigor::Type::Combinator.constant_of(3))
    end

    it "resolves String#upcase on a Constant[String] receiver via unary fold (v0.0.3 C)" do
      type = scope.type_of(parse_expression('"hi".upcase'))

      expect(type).to be_a(Rigor::Type::Constant)
      expect(type.value).to eq("HI")
    end

    it "resolves bool predicates more precisely than RBS when the receiver is a constant (v0.0.3 C)" do
      # `1.zero?` folds to `Constant[false]` — the unary constant-folding catalogue wins over the RBS-widened
      # `Union[Constant[true], Constant[false]]`. When the receiver is *not* a constant, the union representation is
      # still the answer; the broader widening behaviour is exercised below.
      type = scope.type_of(parse_expression("1.zero?"))
      expect(type).to be_a(Rigor::Type::Constant)
      expect(type.value).to be(false)

      union_type = scope.type_of(parse_expression("def f(n); n.zero?; end"))
      # The DefNode's type isn't the body's bool, but the widened-union proof lives in the dedicated unary tests in
      # `constant_folding_spec.rb`.
      expect(union_type).not_to be_nil
    end

    it "constant folding still wins over RBS dispatch when applicable" do
      type = scope.type_of(parse_expression("1 + 2"))

      expect(type).to be_a(Rigor::Type::Constant)
      expect(type.value).to eq(3)
    end

    it "honors Dynamic-receiver dispatch by unwrapping the static facet" do
      dyn_int = Rigor::Type::Combinator.dynamic(Rigor::Type::Combinator.nominal_of(Integer))
      bound = scope.with_local(:x, dyn_int)
      type = bound.type_of(parse_expression("x.succ", scopes: [[:x]]))

      expect(type).to be_a(Rigor::Type::Nominal)
      expect(type.class_name).to eq("Integer")
    end

    it "unions return types when the receiver is a Union" do
      union_type = Rigor::Type::Combinator.union(
        Rigor::Type::Combinator.nominal_of(Integer),
        Rigor::Type::Combinator.nominal_of(String)
      )
      bound = scope.with_local(:x, union_type)
      type = bound.type_of(parse_expression("x.to_s", scopes: [[:x]]))

      expect(type).to be_a(Rigor::Type::Nominal)
      expect(type.class_name).to eq("String")
    end

    it "falls back when one Union member does not implement the method" do
      tracer = Rigor::Inference::FallbackTracer.new
      union_type = Rigor::Type::Combinator.union(
        Rigor::Type::Combinator.nominal_of(Integer),
        Rigor::Type::Combinator.nominal_of(String)
      )
      bound = scope.with_local(:x, union_type)
      node = parse_expression("x.bit_length", scopes: [[:x]])

      type = bound.type_of(node, tracer: tracer)

      expect(type).to equal(Rigor::Type::Combinator.untyped)
      expect(tracer.kinds).to include(Prism::CallNode)
    end

    it "resolves an RBS-only constant (Encoding::Converter) as Singleton" do
      type = scope.type_of(parse_expression("Encoding::Converter"))

      expect(type).to be_a(Rigor::Type::Singleton)
      expect(type.class_name).to eq("Encoding::Converter")
    end

    it "silently propagates Dynamic when the receiver is Dynamic[Top] and no rule matches" do
      tracer = Rigor::Inference::FallbackTracer.new
      bound = scope.with_local(:x, Rigor::Type::Combinator.untyped)
      type = bound.type_of(parse_expression("x.something_unknown", scopes: [[:x]]), tracer: tracer)

      expect(type).to equal(Rigor::Type::Combinator.untyped)
      expect(tracer.kinds).not_to include(Prism::CallNode)
    end
  end

  describe "constant resolution (Slice 2 strengthening, Slice 4 phase 2b semantics)" do
    it "resolves a registered Slice 1 built-in via ConstantReadNode as Singleton" do
      type = scope.type_of(parse_expression("Integer"))

      expect(type).to be_a(Rigor::Type::Singleton)
      expect(type.class_name).to eq("Integer")
    end

    it "resolves Slice 2 built-ins like Hash and StandardError as Singleton" do
      hash_type = scope.type_of(parse_expression("Hash"))
      err_type = scope.type_of(parse_expression("StandardError"))

      expect(hash_type).to be_a(Rigor::Type::Singleton)
      expect(err_type).to be_a(Rigor::Type::Singleton)
      expect(hash_type.class_name).to eq("Hash")
      expect(err_type.class_name).to eq("StandardError")
    end

    it "falls back to Dynamic[Top] for unknown ConstantReadNode names" do
      tracer = Rigor::Inference::FallbackTracer.new
      type = scope.type_of(parse_expression("Foo"), tracer: tracer)

      expect(type).to equal(Rigor::Type::Combinator.untyped)
      expect(tracer.kinds).to include(Prism::ConstantReadNode)
    end

    it "resolves a top-level ConstantPathNode (`::Integer`) as Singleton" do
      type = scope.type_of(parse_expression("::Integer"))

      expect(type).to be_a(Rigor::Type::Singleton)
      expect(type.class_name).to eq("Integer")
    end

    it "falls back to Dynamic[Top] for unregistered ConstantPathNode" do
      tracer = Rigor::Inference::FallbackTracer.new
      type = scope.type_of(parse_expression("Foo::Bar"), tracer: tracer)

      expect(type).to equal(Rigor::Type::Combinator.untyped)
      expect(tracer.kinds).to include(Prism::ConstantPathNode)
    end

    describe "lexical constant lookup (Slice A constant-walk)" do
      it "resolves a ConstantReadNode using the surrounding class path" do
        # Inside `Rigor::CLI::Foo`, a bare `Integer` reference still resolves through the top-level fallback.
        cli_self = Rigor::Type::Combinator.singleton_of("Rigor::CLI::Foo")
        bound = scope.with_self_type(cli_self)
        type = bound.type_of(parse_expression("Integer"))
        expect(type).to be_a(Rigor::Type::Singleton)
        expect(type.class_name).to eq("Integer")
      end

      it "resolves a ConstantPathNode by stripping the lexical prefix one segment at a time" do
        # Inside a hypothetical `IO::SomeNested`, the bare reference `Comparable` (a top-level RBS-core module) still
        # resolves. The walk tries `IO::SomeNested::Comparable` and `IO::Comparable` first (both miss) before falling
        # through to bare `Comparable`.
        nested_self = Rigor::Type::Combinator.singleton_of("IO::SomeNested")
        bound = scope.with_self_type(nested_self)
        type = bound.type_of(parse_expression("Comparable"))
        expect(type).to be_a(Rigor::Type::Singleton)
        expect(type.class_name).to eq("Comparable")
      end

      it "prefers the lexically-qualified candidate when one matches the surrounding path" do
        # `Errno::ENOENT` is RBS-core. Inside `Errno::SomeFakeNested`, a bare `ENOENT` reference walks via
        # `Errno::SomeFakeNested::ENOENT` (miss) → `Errno::ENOENT` (hit).
        nested_self = Rigor::Type::Combinator.singleton_of("Errno::SomeFakeNested")
        bound = scope.with_self_type(nested_self)
        type = bound.type_of(parse_expression("ENOENT"))
        expect(type).to be_a(Rigor::Type::Singleton)
        expect(type.class_name).to eq("Errno::ENOENT")
      end

      it "prefers the most-specific candidate over the bare name when both exist" do
        # `Integer` exists at top level. From inside a class whose path joined to `Integer` would coincidentally match
        # an already-known nominal, the most-specific candidate wins. Here we use a synthetic case that forces the bare
        # match because no Rigor::CLI::Integer is known: Integer still resolves (the bare candidate is reached after the
        # qualified ones miss).
        cli_self = Rigor::Type::Combinator.singleton_of("Rigor::CLI::Foo")
        bound = scope.with_self_type(cli_self)
        type = bound.type_of(parse_expression("Integer"))
        expect(type.class_name).to eq("Integer")
      end

      it "falls back to Dynamic[Top] when no lexical candidate matches" do
        tracer = Rigor::Inference::FallbackTracer.new
        cli_self = Rigor::Type::Combinator.singleton_of("Rigor::CLI::Foo")
        bound = scope.with_self_type(cli_self)
        type = bound.type_of(parse_expression("DefinitelyUnknownConstant"), tracer: tracer)
        expect(type).to equal(Rigor::Type::Combinator.untyped)
        expect(tracer.kinds).to include(Prism::ConstantReadNode)
      end

      it "preserves the pre-walk behaviour at top-level (no self_type set)" do
        # No self_type → only the bare candidate is tried.
        type = scope.type_of(parse_expression("Integer"))
        expect(type).to be_a(Rigor::Type::Singleton)
      end

      it "resolves user-defined classes through Scope#discovered_classes (Slice 7 phase 7)" do
        bound = scope.with_discovery(
          scope.discovery.with(
            discovered_classes: { "Account" => Rigor::Type::Combinator.singleton_of("Account") }.freeze
          )
        )
        type = bound.type_of(parse_expression("Account"))
        expect(type).to be_a(Rigor::Type::Singleton)
        expect(type.class_name).to eq("Account")
      end

      it "resolves in-source constant values through Scope#in_source_constants (Slice 7 phase 9)" do
        constants = { "BUCKETS" => Rigor::Type::Combinator.constant_of(:hello) }.freeze
        bound = scope.with_discovery(scope.discovery.with(in_source_constants: constants))
        type = bound.type_of(parse_expression("BUCKETS"))
        expect(type).to eq(Rigor::Type::Combinator.constant_of(:hello))
      end

      it "in-source value overrides an RBS constant decl of the same name" do
        # Sanity: the RBS constant lookup would normally win; the in-source map takes precedence per Ruby's runtime
        # semantics (user code is the authoritative source for its own constants).
        constants = { "Float::INFINITY" => Rigor::Type::Combinator.constant_of(:overridden) }.freeze
        bound = scope.with_discovery(scope.discovery.with(in_source_constants: constants))
        type = bound.type_of(parse_expression("Float::INFINITY"))
        expect(type).to eq(Rigor::Type::Combinator.constant_of(:overridden))
      end

      it "dispatches a Kernel intrinsic on top-level implicit-self calls (Slice 7 phase 10)" do
        project = Rigor::Scope.empty(environment: Rigor::Environment.for_project)
        type = project.type_of(parse_expression("require_relative('foo')"))
        expect(type).not_to equal(Rigor::Type::Combinator.untyped)
      end

      it "returns Nominal[T] from `Singleton[T].new` for user-defined classes" do
        bound = scope.with_discovery(
          scope.discovery.with(
            discovered_classes: { "ScanAccumulator" => Rigor::Type::Combinator.singleton_of("ScanAccumulator") }.freeze
          )
        )
        type = bound.type_of(parse_expression("ScanAccumulator.new"))
        expect(type).to be_a(Rigor::Type::Nominal)
        expect(type.class_name).to eq("ScanAccumulator")
      end

      it "resolves a non-class constant declared in RBS through Environment#constant_for_name" do
        # `Rigor::Analysis::FactStore::BUCKETS` is declared in sig/rigor/analysis/fact_store.rbs as Array[bucket].
        # singleton_for_name MUST miss (BUCKETS is not a class) and constant_for_name MUST take over.
        project_env = Rigor::Environment.for_project
        project_scope = Rigor::Scope.empty(environment: project_env)
        type = project_scope.type_of(parse_expression("Rigor::Analysis::FactStore::BUCKETS"))
        expect(type).to be_a(Rigor::Type::Nominal)
        expect(type.class_name).to eq("Array")
      end

      it "resolves the same constant through the lexical walk from inside FactStore" do
        # Inside Rigor::Analysis::FactStore the bare `BUCKETS` reference walks the candidate list and lands on the
        # qualified `Rigor::Analysis::FactStore::BUCKETS` decl.
        project_env = Rigor::Environment.for_project
        inner_self = Rigor::Type::Combinator.singleton_of("Rigor::Analysis::FactStore")
        bound = Rigor::Scope.empty(environment: project_env).with_self_type(inner_self)
        type = bound.type_of(parse_expression("BUCKETS"))
        expect(type).to be_a(Rigor::Type::Nominal)
        expect(type.class_name).to eq("Array")
      end
    end

    it "types ConstantWriteNode as the rvalue's type" do
      type = scope.type_of(parse_expression("FOO = 42"))

      expect(type).to be_a(Rigor::Type::Constant)
      expect(type.value).to eq(42)
    end
  end

  describe "class-method dispatch (Slice 4 phase 2b)" do
    it "resolves Integer.sqrt(4) as Nominal[Integer] via singleton dispatch" do
      type = scope.type_of(parse_expression("Integer.sqrt(4)"))

      expect(type).to be_a(Rigor::Type::Nominal)
      expect(type.class_name).to eq("Integer")
    end

    it "resolves Array.new(3) as Tuple[nil, nil, nil] via singleton dispatch (v0.0.7)" do
      # `Array.new(n)` lifts to a per-position `Tuple[Constant[nil] * n]` carrier when `n` is a small
      # `Constant<Integer>`. Oversize `n` falls back to `Nominal[Array]`.
      type = scope.type_of(parse_expression("Array.new(3)"))

      expect(type).to be_a(Rigor::Type::Tuple)
      expect(type.elements).to eq([Rigor::Type::Combinator.constant_of(nil)] * 3)
    end

    it "falls back to Array[untyped] for an oversize Array.new(n)" do
      # Oversize drops the per-position tuple. The element is GRADUAL rather than the `nil` the
      # constructor really put there: a `Nominal` seed is never retracted by a later whole-array
      # rewrite, so `buf = Array.new(256); 256.times { |i| buf[i] = i.to_s }` would carry the
      # placeholder into every read.
      type = scope.type_of(parse_expression("Array.new(1000)"))

      expect(type).to be_a(Rigor::Type::Nominal)
      expect(type.class_name).to eq("Array")
      expect(type.type_args.first).to be_a(Rigor::Type::Dynamic)
    end

    it "resolves Array.new(2) { \"s\" } as Tuple[\"s\", \"s\"] from the block's return (#317)" do
      # The block-bearing `(int size) { (Integer index) -> E } -> void` overload of
      # `Array#initialize` fills every slot from the block's return type, NOT from the
      # two-arg `(int size, ?E default_value)` overload's implicit `nil` default — those two
      # overloads are mutually exclusive at a real call site.
      type = scope.type_of(parse_expression("Array.new(2) { \"s\" }"))

      expect(type).to be_a(Rigor::Type::Tuple)
      expect(type.elements).to eq([Rigor::Type::Combinator.constant_of("s")] * 2)
    end

    it "resolves Array.new(3) { |i| i * 2 } as Tuple[Integer, Integer, Integer] (block with index param)" do
      type = scope.type_of(parse_expression("Array.new(3) { |i| i * 2 }"))

      expect(type).to be_a(Rigor::Type::Tuple)
      expect(type.elements).to eq([Rigor::Type::Combinator.nominal_of("Integer")] * 3)
    end

    it "Array.new(2) (no block) still fills with Constant[nil] elements" do
      # Must-still-fire control: without a block, the two-arg overload's `nil` default
      # genuinely applies, so a downstream `.upcase` on an element genuinely is an error.
      type = scope.type_of(parse_expression("Array.new(2)"))

      expect(type).to be_a(Rigor::Type::Tuple)
      expect(type.elements).to eq([Rigor::Type::Combinator.constant_of(nil)] * 2)
    end

    # Issue #615 — a NON-LITERAL size dropped the per-position tuple AND the element evidence,
    # answering a bare `Array`. That carrier has no element arm at all, which is exactly what the
    # ADR-56 block / loop seams read as an elementless seed, so they closed it over the block's
    # own stores.
    describe "Array.new with a non-literal size (#615)" do
      def sized(source, size_type)
        bound = scope.with_local(:n, size_type).with_local(:flag, Rigor::Type::Combinator.untyped)
        bound.type_of(parse_expression(source, scopes: [%i[n flag]]))
      end

      def integer_size
        Rigor::Type::Combinator.nominal_of("Integer")
      end

      def element_of(type)
        expect(type).to be_a(Rigor::Type::Nominal)
        expect(type.class_name).to eq("Array")
        expect(type.type_args.size).to eq(1)
        type.type_args.first
      end

      it "keeps the no-fill element gradual even when the size is readable as an Integer" do
        # `Array.new(n)` really does fill with `nil`, but a `Nominal` seed gets declared-carrier
        # semantics: the #586 join keeps a seed arm forever and `widen_for_mutator` declines a
        # `Nominal`, so no `[]=` / `fill` / `map!` / `replace` / `concat` can retract it. The
        # allocate-then-fill idiom would carry the placeholder into every read.
        expect(element_of(sized("Array.new(n)", integer_size))).to be_a(Rigor::Type::Dynamic)
      end

      it "keeps an explicit nil fill gradual too" do
        # `Array.new(n, nil)` is the same allocate-then-fill idiom with the placeholder spelled out —
        # concurrent-ruby's `@Resolutions = ::Array.new(count, nil)`, filled by index, then read. A
        # nil-only element would be permanent for the same reason as the no-fill form, so every read
        # of a filled slot would draw `undefined method '…' for nil` on correct code.
        expect(element_of(sized("Array.new(n, nil)", integer_size))).to be_a(Rigor::Type::Dynamic)
      end

      it "keeps a fill that is only PARTLY nil precise" do
        # The guard fires on a nil-ONLY element; an honest optional keeps its arms.
        element = element_of(sized("Array.new(n, flag ? nil : \"s\")", integer_size))
        expect(element.erase_to_rbs).to eq("String | nil")
      end

      it "keeps the element gradual when the size is unreadable" do
        expect(element_of(sized("Array.new(n)", Rigor::Type::Combinator.untyped))).to be_a(Rigor::Type::Dynamic)
      end

      it "keeps the element gradual for the literal copy form" do
        # `Array.new(x)` is Ruby's COPY overload when its single argument is array-convertible:
        # `Array.new([1, 2])` is `[1, 2]`, not two nils.
        expect(element_of(scope.type_of(parse_expression('Array.new(["x", "y"])')))).to be_a(Rigor::Type::Dynamic)
      end

      it "seeds the fill value's class, not its pinned value" do
        # Value pinning is dropped for `hash_new_lift`'s reason: the slots are rewritten over the
        # array's lifetime, so `Array["x"]` would let a later `a[i] == "x"` constant-fold.
        element = element_of(sized('Array.new(n, "x")', Rigor::Type::Combinator.untyped))
        expect(element).to eq(Rigor::Type::Combinator.nominal_of("String"))
      end

      it "seeds the block's result for the block form" do
        element = element_of(sized("Array.new(n) { 0 }", Rigor::Type::Combinator.untyped))
        expect(element).to eq(Rigor::Type::Combinator.nominal_of("Integer"))
      end

      it "widens a literal container result one step in" do
        # `Array.new(n) { [] }` builds n INDEPENDENT arrays that the program then appends to;
        # `Array[Tuple[]]` would claim every one of them stays empty, so `adj[i].first` reads nil.
        element = element_of(sized("Array.new(n) { [] }", Rigor::Type::Combinator.untyped))
        expect(element_of(element)).to be_a(Rigor::Type::Dynamic)
      end

      it "widens a UNION of literal containers memberwise" do
        # Judging the union wholesale left every arm a fixed-arity tuple, so `a[0] << 5` then
        # `a[0].last == 5` folded always-falsey on correct code. Widened memberwise the two arms
        # collapse into one `Array[Integer]`.
        element = element_of(sized("Array.new(n) { flag ? [1] : [2] }", Rigor::Type::Combinator.untyped))
        expect(element_of(element)).to eq(Rigor::Type::Combinator.nominal_of("Integer"))
      end

      it "widens only the container members of a mixed union" do
        # The fill form's spelling of the same shape: the `String` arm is not a container and
        # passes through, while the empty tuple still widens.
        element = element_of(sized('Array.new(n, flag ? [] : "s")', Rigor::Type::Combinator.untyped))
        expect(element).to be_a(Rigor::Type::Union)
        expect(element.members).to include(Rigor::Type::Combinator.nominal_of("String"))
        arrays = element.members.grep(Rigor::Type::Nominal).select { |m| m.class_name == "Array" }
        expect(arrays.size).to eq(1)
        expect(arrays.first.type_args.first).to be_a(Rigor::Type::Dynamic)
      end

      it "keeps a single literal container result precise" do
        # Must-still-succeed: memberwise widening must not flatten the one-arm case to `untyped`,
        # and a NON-container nested value stays exactly where it was.
        element = element_of(sized("Array.new(n) { [1] }", Rigor::Type::Combinator.untyped))
        expect(element_of(element)).to eq(Rigor::Type::Combinator.nominal_of("Integer"))
      end

      it "widens a container nested INSIDE the result, not only the outermost one" do
        # One level of widening only moved the wrong-precise answer one level in: `Array[Array[[1]]]`
        # left the inner tuple fixed-arity, so `a[0][0] << 5; a[0][0].last == 5` folded always-falsey.
        element = element_of(sized("Array.new(n) { [[1]] }", Rigor::Type::Combinator.untyped))
        expect(element_of(element_of(element))).to eq(Rigor::Type::Combinator.nominal_of("Integer"))
      end

      it "widens a HashShape nested inside the result" do
        element = element_of(sized("Array.new(n) { [{ k: 1 }] }", Rigor::Type::Combinator.untyped))
        inner = element_of(element)
        expect(inner).to be_a(Rigor::Type::Nominal)
        expect(inner.class_name).to eq("Hash")
        expect(inner.type_args).to eq([Rigor::Type::Combinator.nominal_of("Symbol"),
                                       Rigor::Type::Combinator.nominal_of("Integer")])
      end

      it "widens through a HashShape's values into a nested container" do
        element = element_of(sized("Array.new(n, { k: [1] })", Rigor::Type::Combinator.untyped))
        expect(element.class_name).to eq("Hash")
        expect(element_of(element.type_args.last)).to eq(Rigor::Type::Combinator.nominal_of("Integer"))
      end

      it "leaves the zero-argument constructor elementless" do
        # Must-still-succeed: `Array.new` really does build an EMPTY array, so it carries no
        # element arm and the seams close it over the block's stores exactly as `[]` is closed.
        type = scope.type_of(parse_expression("Array.new"))

        expect(type).to be_a(Rigor::Type::Nominal)
        expect(type.type_args).to be_empty
      end
    end

    it "Hash.new(0) lifts to Hash[untyped, Integer] (B9 default-arg fold)" do
      type = scope.type_of(parse_expression("Hash.new(0)"))

      expect(type).to be_a(Rigor::Type::Nominal)
      expect(type.class_name).to eq("Hash")
      expect(type.type_args[1]).to eq(Rigor::Type::Combinator.nominal_of("Integer"))
    end

    it "a Hash.new(0) read of any key surfaces the default's type" do
      read = scope.type_of(parse_expression("Hash.new(0)[:missing]"))

      expect(read).to eq(Rigor::Type::Combinator.nominal_of("Integer"))
    end

    it "Hash.new (no default) keeps the bare Nominal[Hash] answer" do
      type = scope.type_of(parse_expression("Hash.new"))

      expect(type).to be_a(Rigor::Type::Nominal)
      expect(type.class_name).to eq("Hash")
      expect(type.type_args).to(satisfy { |a| a.nil? || a.empty? })
    end

    it "Hash.new { block } declines (no value type at the :new site)" do
      type = scope.type_of(parse_expression("Hash.new { |h, k| k }"))

      expect(type).to be_a(Rigor::Type::Nominal)
      expect(type.class_name).to eq("Hash")
      expect(type.type_args).to(satisfy { |a| a.nil? || a.empty? })
    end

    it "Range.new(1, 5) lifts to Constant[1..5]" do
      type = scope.type_of(parse_expression("Range.new(1, 5)"))

      expect(type).to be_a(Rigor::Type::Constant)
      expect(type.value).to eq(1..5)
    end

    it "Range.new(1, 5, true) lifts to Constant[1...5] (exclusive)" do
      type = scope.type_of(parse_expression("Range.new(1, 5, true)"))

      expect(type).to be_a(Rigor::Type::Constant)
      expect(type.value).to eq(1...5)
    end

    it "Range.new(\"a\", \"z\") lifts to Constant[\"a\"..\"z\"]" do
      type = scope.type_of(parse_expression("Range.new(\"a\", \"z\")"))

      expect(type).to be_a(Rigor::Type::Constant)
      expect(type.value).to eq("a".."z")
    end

    it "Range.new with a dynamic endpoint falls back to Nominal[Range]" do
      type = scope.type_of(parse_expression("Range.new(rand.to_i, 10)"))

      expect(type).to be_a(Rigor::Type::Nominal)
      expect(type.class_name).to eq("Range")
    end

    it "Integer.new resolves to Nominal[Integer] via inherited Class#new" do
      type = scope.type_of(parse_expression("Integer.new"))

      expect(type).to be_a(Rigor::Type::Nominal)
      expect(type.class_name).to eq("Integer")
    end

    it "Integer.name resolves to Nominal[String] via Module#name" do
      type = scope.type_of(parse_expression("Integer.name"))

      expect(type).to be_a(Rigor::Type::Nominal)
      expect(type.class_name).to eq("String")
    end

    it "Singleton[Foo] for an unknown method falls back to Dynamic[Top]" do
      tracer = Rigor::Inference::FallbackTracer.new
      type = scope.type_of(
        parse_expression("Integer.this_class_method_does_not_exist"),
        tracer: tracer
      )

      expect(type).to equal(Rigor::Type::Combinator.untyped)
      expect(tracer.kinds).to include(Prism::CallNode)
    end
  end

  describe "overload selection (Slice 4 phase 2c)" do
    it "selects the 1-arg overload of Array#first based on arity, on a non-Tuple receiver" do
      # A genuine `Array[Elem]` receiver (not a literal Tuple carrier) still routes through
      # `OverloadSelector`'s arity-based dispatch to the `(::int n) -> ::Array[Elem]` overload, which
      # erases to `Nominal[Array]`. `ShapeDispatch` only claims `first(n)` for a `Type::Tuple` receiver
      # (see the sibling example below), so a plain `Nominal[Array]` local still exercises this path.
      array_int = Rigor::Type::Combinator.nominal_of(Array, type_args: [Rigor::Type::Combinator.nominal_of(Integer)])
      bound = scope.with_local(:xs, array_int)
      type = bound.type_of(parse_expression("xs.first(2)", scopes: [[:xs]]))

      expect(type).to be_a(Rigor::Type::Nominal)
      expect(type.class_name).to eq("Array")
    end

    it "folds `first(n)` on a literal Tuple to the precise sub-Tuple (#121) instead of the wide overload" do
      # `[1, 2, 3]` is a `Tuple[Constant…]` carrier, so `ShapeDispatch` claims `first(n)` before
      # `OverloadSelector` ever sees the call — see `tuple_first_n` in `shape_dispatch.rb`.
      type = scope.type_of(parse_expression("[1, 2, 3].first(2)"))

      expect(type).to eq(Rigor::Type::Combinator.tuple_of(
                           Rigor::Type::Combinator.constant_of(1), Rigor::Type::Combinator.constant_of(2)
                         ))
    end

    it "still resolves the 0-arg overload of Array#first" do
      # `() -> Elem` — narrows to the precise first member of the Tuple shape rather than returning the projected `Elem`
      # union from the underlying `Array#first`.
      type = scope.type_of(parse_expression("[1, 2, 3].first"))

      expect(type).to eq(Rigor::Type::Combinator.constant_of(1))
    end

    it "selects the 0-arg singleton overload of Array.new" do
      type = scope.type_of(parse_expression("Array.new"))

      expect(type).to be_a(Rigor::Type::Nominal)
      expect(type.class_name).to eq("Array")
    end

    it "Hash literal carries HashShape{a: 1, b: 2} (Slice 5 phase 1)" do
      type = scope.type_of(parse_expression("{ a: 1, b: 2 }"))
      expect(type).to be_a(Rigor::Type::HashShape)
      expect(type.pairs.keys).to eq(%i[a b])
      expect(type.pairs[:a]).to eq(Rigor::Type::Combinator.constant_of(1))
      expect(type.pairs[:b]).to eq(Rigor::Type::Combinator.constant_of(2))
    end

    it "Hash literal with numeric keys carries a HashShape with eql?-distinct 1 and 1.0" do
      type = scope.type_of(parse_expression("{ 1 => 1, 1 => 2, 1.0 => 3, 1.00 => 4 }"))
      expect(type).to be_a(Rigor::Type::HashShape)
      expect(type.pairs.keys).to eq([1, 1.0])
      expect(type.pairs[1]).to eq(Rigor::Type::Combinator.constant_of(2))
      expect(type.pairs[1.0]).to eq(Rigor::Type::Combinator.constant_of(4))
    end

    it "Hash literal with true/false/nil keys carries a HashShape" do
      type = scope.type_of(parse_expression("{ true => 1, false => 2, nil => 3 }"))
      expect(type).to be_a(Rigor::Type::HashShape)
      expect(type.pairs.keys).to eq([true, false, nil])
      expect(type.pairs[nil]).to eq(Rigor::Type::Combinator.constant_of(3))
    end

    it "duplicate symbol keys are last-wins, matching the runtime" do
      type = scope.type_of(parse_expression("{ a: 1, a: 2 }"))
      expect(type).to be_a(Rigor::Type::HashShape)
      expect(type.pairs).to eq({ a: Rigor::Type::Combinator.constant_of(2) })
    end

    it "a computed key still degrades the whole literal to Hash[K, V]" do
      type = scope.type_of(parse_expression("{ [1].size => 1, a: 2 }"))
      expect(type).to be_a(Rigor::Type::Nominal)
      expect(type.class_name).to eq("Hash")
    end

    it "a splatted entry still degrades the whole literal to Hash[K, V]" do
      type = scope.type_of(parse_expression("{ a: 1, **{ b: 2 } }"))
      expect(type).to be_a(Rigor::Type::Nominal)
      expect(type.class_name).to eq("Hash")
    end

    # `o = { a: :z }; { **o, b: :y }` typed `Hash[:b, :y]`: the splatted entry was skipped, not joined. Each splat
    # now adds what the analysis reads of the copied hash plus a `Dynamic[top]` arm, so a copy the code writes
    # into keeps growing (`MutationRejoin` regrows only a carrier with a gradual arm).
    describe "a **splat entry's key and value types" do
      let(:c) { Rigor::Type::Combinator }
      let(:untyped) { c.untyped }

      def splat_literal(splatted, source = "{ **o, b: :y }")
        scope.with_local(:o, splatted).type_of(parse_expression(source, scopes: [[:o]]))
      end

      def hash_of(key, value)
        c.nominal_of(Hash, type_args: [key, value])
      end

      # The literal `{ **o, b: :y }` for a splat the analysis reads as `[key, value]`.
      def b_joined(key, value)
        hash_of(c.union(key, c.constant_of(:b), untyped), c.union(value, c.constant_of(:y), untyped))
      end

      it "keeps the splat-free literal a HashShape (control)" do
        expect(splat_literal(untyped, "{ a: :z, b: :y }"))
          .to eq(c.hash_shape_of({ a: c.constant_of(:z), b: c.constant_of(:y) }))
      end

      it "joins a shape's keys and values, optional ones included, and a Dynamic[top] arm" do
        shape = c.hash_shape_of({ a: c.constant_of(:z), c: c.constant_of(1) }, optional_keys: [:c])
        keys = c.union(c.constant_of(:a), c.constant_of(:c))
        values = c.union(c.constant_of(:z), c.constant_of(1))
        expect(splat_literal(shape)).to eq(b_joined(keys, values))
        expect(splat_literal(shape, "{ **o }")).to eq(hash_of(c.union(keys, untyped), c.union(values, untyped)))
        expect(splat_literal(c.hash_shape_of({ a: c.constant_of(:z) }, extra_keys: :open)))
          .to eq(b_joined(c.constant_of(:a), c.constant_of(:z)))
      end

      it "joins a Hash[K, V]'s type arguments, read through a non-empty-hash difference too" do
        expect(splat_literal(hash_of(c.nominal_of(String), c.nominal_of(Integer))))
          .to eq(b_joined(c.nominal_of(String), c.nominal_of(Integer)))
        expect(splat_literal(c.non_empty_hash(c.nominal_of(String), c.nominal_of(Integer))))
          .to eq(b_joined(c.nominal_of(String), c.nominal_of(Integer)))
      end

      it "joins the members of a union it can read" do
        shape = c.hash_shape_of({ a: c.constant_of(:z) })
        [c.union(shape, c.constant_of(nil)), c.union(shape, c.nominal_of(Integer))].each do |splatted|
          expect(splat_literal(splatted)).to eq(b_joined(c.constant_of(:a), c.constant_of(:z))),
                                             "for #{splatted.describe}"
        end
      end

      it "adds only the Dynamic[top] arm for a splat it cannot read" do
        pair = c.nominal_of("Pair", type_args: [c.nominal_of(String), c.nominal_of(Integer)])
        [untyped, c.constant_of(nil), c.hash_shape_of({}), c.nominal_of(Hash),
         c.nominal_of("ActiveSupport::HashWithIndifferentAccess"), pair,
         c.dynamic(hash_of(c.nominal_of(String), c.nominal_of(Integer))), c.nominal_of(Integer)].each do |splatted|
          expect(splat_literal(splatted)).to eq(hash_of(c.union(c.constant_of(:b), untyped),
                                                        c.union(c.constant_of(:y), untyped))),
                                             "for #{splatted.describe}"
        end
        expect(splat_literal(c.constant_of(nil), "{ **o }")).to eq(hash_of(untyped, untyped))
      end

      it "adds only the Dynamic[top] arm for an anonymous **" do
        def_node = parse_expression("def forward(**) = { **, b: :y }")
        expect(scope.type_of(def_node.body.body.first))
          .to eq(hash_of(c.union(c.constant_of(:b), untyped), c.union(c.constant_of(:y), untyped)))
      end

      it "types a keyword-hash argument the same way" do
        call = parse_expression("f(**o, b: :y)", scopes: [[:o]])
        keywords = call.arguments.arguments.first
        expect(keywords).to be_a(Prism::KeywordHashNode)
        expect(scope.with_local(:o, c.hash_shape_of({ a: c.constant_of(:z) })).type_of(keywords))
          .to eq(b_joined(c.constant_of(:a), c.constant_of(:z)))
      end
    end

    it "Hash#fetch returns the precise value for a static key (Slice 5 phase 2)" do
      type = scope.type_of(parse_expression("{ a: 1, b: 2 }.fetch(:a)"))
      expect(type).to eq(Rigor::Type::Combinator.constant_of(1))
    end

    it "Array#first(n) returns Array carrying the same Elem (end-to-end), on a non-Tuple receiver" do
      # As above: only a genuine `Nominal[Array]` receiver exercises the RBS overload path — a literal
      # `Tuple` carrier now folds `first(n)` to a precise sub-Tuple instead (#121; see the dedicated
      # example earlier in this describe block).
      union_elem = Rigor::Type::Combinator.union(
        Rigor::Type::Combinator.constant_of(1),
        Rigor::Type::Combinator.constant_of(2),
        Rigor::Type::Combinator.constant_of(3)
      )
      array_union = Rigor::Type::Combinator.nominal_of(Array, type_args: [union_elem])
      bound = scope.with_local(:xs, array_union)
      type = bound.type_of(parse_expression("xs.first(2)", scopes: [[:xs]]))

      expect(type).to be_a(Rigor::Type::Nominal)
      expect(type.class_name).to eq("Array")
      expect(type.type_args.size).to eq(1)
      element = type.type_args.first
      expect(element).to be_a(Rigor::Type::Union)
      expect(element.members.map(&:value)).to contain_exactly(1, 2, 3)
    end

    it "falls back to the first overload when no overload accepts the args" do
      # Integer#+ has overloads for Integer/Float/Rational/Complex. Symbol matches none, so the selector falls back to
      # the first overload (Integer) and returns Nominal[Integer].
      union_recv = Rigor::Type::Combinator.nominal_of(Integer)
      sym_arg = Rigor::Type::Combinator.constant_of(:foo)

      result = Rigor::Inference::MethodDispatcher.dispatch(
        receiver_type: union_recv,
        method_name: :+,
        arg_types: [sym_arg],
        environment: scope.environment
      )

      expect(result).to be_a(Rigor::Type::Nominal)
      expect(result.class_name).to eq("Integer")
    end
  end

  describe "containers and definitions (Slice 2 strengthening)" do
    it "types HashNode with static symbol keys as HashShape (Slice 5 phase 1)" do
      type = scope.type_of(parse_expression("{ a: 1, b: 2 }"))

      expect(type).to be_a(Rigor::Type::HashShape)
      expect(type.pairs.keys).to eq(%i[a b])
    end

    it "types empty HashNode as the empty HashShape{} carrier (v0.0.7)" do
      # `{}` resolves to `HashShape{}` (closed, no pairs) so HashShape projections (`empty?`, `count`, `first`, `keys`,
      # `values`) fold against it. Both carriers erase to plain `Hash` for RBS interop.
      type = scope.type_of(parse_expression("{}"))

      expect(type).to be_a(Rigor::Type::HashShape)
      expect(type.pairs).to eq({})
    end

    it "types InterpolatedStringNode as Nominal[String]" do
      type = scope.type_of(parse_expression("\"foo \#{42}\""))

      expect(type).to be_a(Rigor::Type::Nominal)
      expect(type.class_name).to eq("String")
    end

    it "types InterpolatedSymbolNode as Nominal[Symbol]" do
      type = scope.type_of(parse_expression(":\"foo\#{42}\""))

      expect(type).to be_a(Rigor::Type::Nominal)
      expect(type.class_name).to eq("Symbol")
    end

    it "types DefNode as Constant<Symbol> of the method name" do
      type = scope.type_of(parse_expression("def my_method; end"))

      expect(type).to be_a(Rigor::Type::Constant)
      expect(type.value).to eq(:my_method)
    end

    it "propagates ClassNode body to the last expression's type" do
      type = scope.type_of(parse_expression("class Foo; 42; end"))

      expect(type).to be_a(Rigor::Type::Constant)
      expect(type.value).to eq(42)
    end

    it "types an empty class as Constant<nil>" do
      type = scope.type_of(parse_expression("class Foo; end"))

      expect(type.value).to be_nil
    end

    it "propagates ModuleNode body to the last expression's type" do
      type = scope.type_of(parse_expression("module Foo; :ok; end"))

      expect(type.value).to eq(:ok)
    end

    it "types AliasMethodNode/UndefNode as Constant<nil>" do
      alias_type = scope.type_of(parse_expression("alias new_name old_name"))
      undef_type = scope.type_of(parse_expression("undef foo"))

      expect(alias_type.value).to be_nil
      expect(undef_type.value).to be_nil
    end
  end

  describe "variables and self (Slice 2 strengthening)" do
    let(:tracer) { Rigor::Inference::FallbackTracer.new }

    it "silently types SelfNode as Dynamic[Top] when scope has no self_type" do
      type = scope.type_of(parse_expression("self"), tracer: tracer)

      expect(type).to equal(Rigor::Type::Combinator.untyped)
      expect(tracer).to be_empty
    end

    it "types SelfNode as the scope's self_type when one is set (Slice A-engine)" do
      foo = Rigor::Type::Combinator.nominal_of("Foo")
      bound = scope.with_self_type(foo)
      type = bound.type_of(parse_expression("self"), tracer: tracer)
      expect(type).to eq(foo)
      expect(tracer).to be_empty
    end

    it "silently types InstanceVariableReadNode as Dynamic[Top]" do
      type = scope.type_of(parse_expression("@x"), tracer: tracer)

      expect(type).to equal(Rigor::Type::Combinator.untyped)
      expect(tracer).to be_empty
    end

    it "types InstanceVariableWriteNode as the rvalue type" do
      type = scope.type_of(parse_expression("@x = 7"), tracer: tracer)

      expect(type.value).to eq(7)
      expect(tracer).to be_empty
    end

    it "silently types ClassVariableReadNode as Dynamic[Top]" do
      type = scope.type_of(parse_expression("@@x"), tracer: tracer)

      expect(type).to equal(Rigor::Type::Combinator.untyped)
      expect(tracer).to be_empty
    end

    it "types an UNBOUND InstanceVariableOrWriteNode as the rvalue (the memoization idiom)" do
      # `def self.default = @default ||= new` — nothing wrote `@default` on any path the analyzer saw,
      # so the stored value is the rvalue. ADR-5 optimism; the bound case below takes the union.
      type = scope.type_of(parse_expression("@x ||= 7"), tracer: tracer)

      expect(type).to eq(Rigor::Type::Combinator.constant_of(7))
      expect(tracer).to be_empty
    end

    it "types a BOUND InstanceVariableOrWriteNode as the value it stores, not the rvalue alone" do
      # `@x ||= 7` evaluates to `@x` whenever `@x` is already truthy (issue #617 residue (3)). This is
      # `StatementEvaluator#compound_result_type`'s answer; the two paths must not disagree. Issue
      # #3856 — a `String` binding excludes nil/false, so the rvalue is unreachable and never joins:
      # the stored value is the binding alone. (Round 3: a Nominal current no longer proves the drop
      # on its own — an unmarked leaky write can hold that type — so this pin seeds a Constant.)
      bound = scope.with_ivar(:@x, Rigor::Type::Combinator.constant_of("bound"))
      type = bound.type_of(parse_expression("@x ||= 7"))

      expect(type).to eq(Rigor::Type::Combinator.constant_of("bound"))
    end

    it "folds InstanceVariableOrWriteNode to the rvalue when the target is provably falsey" do
      bound = scope.with_ivar(:@x, Rigor::Type::Combinator.constant_of(nil))

      expect(bound.type_of(parse_expression("@x ||= 7")).value).to eq(7)
    end

    # The memoization reading needs an rvalue that can store something truthy. `def self.settings =
    # (@settings ||= raise("boot first"))` returns only when a write the analyzer did not see set
    # `@settings`, so its value is that binding, never the rvalue's `bot` — the index and constant rules'
    # guard exception, carried to the variable targets.
    describe "an unbound `||=` whose rvalue has no truthy part" do
      it "reads a `||= raise` guard as the binding it guards, for every variable kind" do
        ["@x", "@@x", "$x", "x"].each do |target|
          type = scope.type_of(parse_expression("#{target} ||= raise(\"boot first\")"))

          expect([target, type.describe]).to eq([target, "Dynamic[top]"])
        end
      end

      it "keeps the unseen binding beside an rvalue that is never truthy" do
        # `@flag ||= false` answers `true` once another method stored `true`.
        expect(scope.type_of(parse_expression("@x ||= nil")).describe).to eq("Dynamic[top]?")
        expect(scope.type_of(parse_expression("@x ||= false")).describe).to eq("Dynamic[top] | false")
      end

      it "agrees with the statement evaluator's answer for the same write" do
        ["@x", "@@x", "$x", "x"].product(['raise("boot first")', "nil", "false"]).each do |target, rvalue|
          node = parse_expression("#{target} ||= #{rvalue}")
          statement_type, = scope.evaluate(node)

          expect([target, rvalue, scope.type_of(node)]).to eq([target, rvalue, statement_type])
        end
      end

      it "keeps the memo reading for an rvalue with a truthy part (control)" do
        expect(scope.type_of(parse_expression("@x ||= (7 if rand > 0.5)")).describe).to eq("7?")
      end

      it "keeps a bound target's truthy value past the guard (control)" do
        bound = scope.with_ivar(:@x, Rigor::Type::Combinator.nominal_of("String"))

        expect(bound.type_of(parse_expression('@x ||= raise("boot first")')).describe).to eq("String")
      end

      it "still reads a provably falsey target's guard as raising (control)" do
        bound = scope.with_ivar(:@x, Rigor::Type::Combinator.constant_of(nil))

        expect(bound.type_of(parse_expression('@x ||= raise("boot first")')).describe).to eq("bot")
      end
    end

    # `&&=` is no memo: an unset target returns its own `nil` without evaluating the rvalue, so an unbound `&&=`
    # reads the binding something the analyzer did not see stored beside the rvalue — the statement evaluator's
    # `falsey(Dynamic[top]) | rhs`, never the rvalue alone.
    describe "an unbound `&&=`" do
      it "reads the unseen binding beside the rvalue, for every variable kind" do
        ["@x", "@@x", "$x", "x"].each do |target|
          type = scope.type_of(parse_expression("#{target} &&= 7"), tracer: tracer)

          expect([target, type.describe]).to eq([target, "7 | Dynamic[top]"])
        end
        expect(tracer).to be_empty
      end

      it "agrees with the statement evaluator's answer for the same write" do
        ["@x", "@@x", "$x", "x"].product(["7", 'raise("b")']).each do |target, rvalue|
          node = parse_expression("#{target} &&= #{rvalue}")
          statement_type, = scope.evaluate(node)

          expect([target, rvalue, scope.type_of(node)]).to eq([target, rvalue, statement_type])
        end
      end

      it "types a bound target's `&&=` as the value it stores (control)" do
        bound = scope.with_ivar(:@x, Rigor::Type::Combinator.nominal_of("String"))

        expect(bound.type_of(parse_expression("@x &&= 7"))).to eq(Rigor::Type::Combinator.constant_of(7))
      end
    end

    describe "ivar/cvar/global reads consult Scope bindings (Slice 7 phase 1)" do
      it "returns the bound type for an InstanceVariableReadNode" do
        bound = scope.with_ivar(:@x, Rigor::Type::Combinator.constant_of(7))
        type = bound.type_of(parse_expression("@x"))
        expect(type).to eq(Rigor::Type::Combinator.constant_of(7))
      end

      it "returns the bound type for a ClassVariableReadNode" do
        bound = scope.with_cvar(:@@k, Rigor::Type::Combinator.constant_of("v"))
        type = bound.type_of(parse_expression("@@k"))
        expect(type).to eq(Rigor::Type::Combinator.constant_of("v"))
      end

      it "returns the bound type for a GlobalVariableReadNode" do
        bound = scope.with_global(:$g, Rigor::Type::Combinator.constant_of(42))
        type = bound.type_of(parse_expression("$g"))
        expect(type).to eq(Rigor::Type::Combinator.constant_of(42))
      end

      it "falls through to Dynamic[Top] (without a fallback event) when no binding exists" do
        type = scope.type_of(parse_expression("@unbound"), tracer: tracer)
        expect(type).to equal(Rigor::Type::Combinator.untyped)
        expect(tracer).to be_empty
      end
    end
  end

  describe "parameter and block positions (Slice 2 strengthening)" do
    let(:tracer) { Rigor::Inference::FallbackTracer.new }

    it "silently types ParametersNode and its parameter children as Dynamic[Top]" do
      def_node = parse_expression("def foo(a, b: 1, *c, **d, &e); end")
      params = def_node.parameters

      expect(scope.type_of(params, tracer: tracer)).to equal(Rigor::Type::Combinator.untyped)
      params.requireds.each do |param|
        expect(scope.type_of(param, tracer: tracer)).to equal(Rigor::Type::Combinator.untyped)
      end
      expect(tracer).to be_empty
    end

    it "silently types BlockNode/BlockParametersNode/BlockArgumentNode as Dynamic[Top]" do
      call_node = parse_expression("foo(&blk) { |x| x }")
      block_node = call_node.block

      expect(scope.type_of(block_node, tracer: tracer)).to equal(Rigor::Type::Combinator.untyped)
      expect(scope.type_of(block_node.parameters, tracer: tracer)).to equal(Rigor::Type::Combinator.untyped)
      expect(tracer).to be_empty
    end
  end

  describe "`&:symbol` block-pass dispatcher recognition (ADR-14 gap #3 d)" do
    let(:project_scope) { Rigor::Scope.empty(environment: Rigor::Environment.for_project) }

    it "selects the block-bearing overload of Hash#transform_values for &:freeze" do
      type = project_scope.type_of(parse_expression('{ a: "x" }.transform_values(&:freeze)'))

      # Without the gap-(d) fix, this resolves to `Enumerator[...]` via the no-block overload. With the per-pair
      # HashShape fold (added alongside ADR-14 gap-(d)), the result is a precise `HashShape` rather than the widened
      # `Hash` — both confirm the block-bearing overload was selected.
      expect(type).to be_a(Rigor::Type::HashShape)
      expect(type.pairs.keys).to eq([:a])
    end

    it "per-pair folds Hash#transform_keys into a HashShape when the block yields a constant key" do
      type = project_scope.type_of(parse_expression("{ a: 1 }.transform_keys { |k| k.to_s }"))

      expect(type).to be_a(Rigor::Type::HashShape)
      expect(type.pairs.keys).to eq(["a"])
      expect(type.pairs.values.map(&:value)).to eq([1])
    end

    it "declines Hash#transform_keys (falls back to the nominal Hash carrier) for a non-constant new key" do
      type = project_scope.type_of(parse_expression("{ a: 1 }.transform_keys { |k| rand }"))

      expect(type.class_name).to eq("Hash")
    end

    it "per-element folds Array#map for &:to_s into a Tuple" do
      type = project_scope.type_of(parse_expression("[1, 2, 3].map(&:to_s)"))

      # The per-element block fold now recognises the `&:symbol` shorthand: the symbol is dispatched as a zero-arg
      # method on each Tuple element, so `[1, 2, 3].map(&:to_s)` folds to `Tuple[Constant["1"], Constant["2"],
      # Constant["3"]]` — strictly tighter than the RBS-projected `Array[String]`.
      expect(type).to be_a(Rigor::Type::Tuple)
      expect(type.elements.map(&:value)).to eq(%w[1 2 3])
    end
  end

  # Issue #3856 round 2 (S1/m4) — a source-assigned constant has no mark channel, so `||=` over it
  # keeps the fallback; a constant no source file writes still proves. A class-body-bound value is
  # stamped derived (Arm K), so the guard declines and keeps the fallback the pre-#3856 engine dropped.
  describe "`||=` over a constant target and class-body values (#3856 round 2)", type: :runner do
    def dumped_types(source)
      result = analyze(%(require "rigor/testing"\ninclude Rigor::Testing\n#{source}))
      result.diagnostics.filter_map do |diagnostic|
        diagnostic.message.delete_prefix("dump_type: ") if diagnostic.message.start_with?("dump_type")
      end
    end

    # The files: form, not the in-memory source: the exclusion reads the constant-writers census,
    # which only a workspace run builds (see RunnerHelpers#analyze).
    it "keeps the fallback on `||=` over a source-assigned constant" do
      source = "require \"rigor/testing\"\ninclude Rigor::Testing\n" \
               "X3856SRC = ARGV.first\ndump_type(X3856SRC ||= :fallback)\n"
      result = analyze(nil, files: { "code.rb" => source })
      dumped = result.diagnostics.filter_map do |diagnostic|
        diagnostic.message.delete_prefix("dump_type: ") if diagnostic.message.start_with?("dump_type")
      end

      expect(dumped).to eq([":fallback | String"])
    end

    it "drops the fallback on `||=` over a declarational constant" do
      expect(dumped_types("dump_type(Integer ||= 1)\n")).to eq(["singleton(Integer)"])
    end

    # Round 3 (S1-residual): unmarked leaky Nominal bindings keep the union on `||=`, exactly as
    # the same binding behind `||` does.
    it "keeps the fallback on `||=` over a pattern-bound variable" do
      expect(dumped_types("hp3856 = { v: ARGV.first }\nhp3856 => { v: vp3856 }\ndump_type(vp3856 ||= :fb5)\n"))
        .to eq([":fb5 | String"])
    end

    it "keeps the fallback on `||=` over an `&&=`-seeded variable" do
      expect(dumped_types("ws3856 = \"seed\"\nws3856 &&= ARGV.first\ndump_type(ws3856 ||= :fb3)\n"))
        .to eq([":fb3 | String"])
    end

    it "keeps the fallback on `||=` over a nil-seeded variable" do
      expect(dumped_types("wn3856 = nil\nwn3856 ||= ARGV.first\ndump_type(wn3856 ||= :fb)\n"))
        .to eq([":fb | String"])
    end

    it "keeps the fallback on `||=` over a block-parameter variable" do
      expect(dumped_types("[[ARGV.first]].each { |ab3856, _bb| dump_type(ab3856 ||= :fb_blk) }\n"))
        .to eq([":fb_blk | String"])
    end

    # Round 5 (Severe) — an inferred (project-defined) outermost call re-exports a leaky value
    # verbatim; its bare-Nominal inferred return carries no mark, so the drop must not fire.
    it "keeps the fallback behind a receiverless inferred identity call" do
      source = "def tm3856r5(x); x; end\n" \
               "hp3856r5 = { v: ARGV.first }\nhp3856r5 => { v: vp3856r5 }\n" \
               "dump_type(tm3856r5(vp3856r5) || :fb_r5)\n"
      expect(dumped_types(source)).to eq([":fb_r5 | String"])
    end

    it "keeps the fallback behind an explicit-receiver inferred identity call" do
      source = "class O3856R5; def m(x); x; end; end\n" \
               "hp3856r5 = { v: ARGV.first }\nhp3856r5 => { v: vp3856r5 }\n" \
               "dump_type(O3856R5.new.m(vp3856r5) || :fb_r5x)\n"
      expect(dumped_types(source)).to eq([":fb_r5x | String"])
    end

    # Round 7 (F2) — an attribute `||=` over a Nominal slot a leaky write seeded keeps the union,
    # mirroring the local path's genuine-Constant requirement.
    it "keeps the fallback on an attribute `||=` over a leaky-seeded slot" do
      source = "o3856r7 = Box3856R7.new\n" \
               "hp3856r7 = { v: ARGV.first }\nhp3856r7 => { v: vp3856r7 }\n" \
               "o3856r7.name = vp3856r7\ndump_type(o3856r7.name ||= :fb_r7)\n"
      result = analyze(nil, files: { "code.rb" => source },
                            sig: { "code.rbs" => "class Box3856R7\n  attr_accessor name: String\nend\n" })
      dumped = result.diagnostics.filter_map do |diagnostic|
        diagnostic.message.delete_prefix("dump_type: ") if diagnostic.message.start_with?("dump_type")
      end

      expect(dumped).to eq([":fb_r7 | String"])
    end

    # Round 7 (Nit 5a) — the attribute `&&=` proven block takes the same genuine-Constant
    # requirement: a Nominal FalseClass slot keeps the union.
    it "keeps the union on an attribute `&&=` over a Nominal slot" do
      source = "o3856r7b = Box3856R7b.new\n" \
               "dump_type(o3856r7b.flag &&= :rhs_r7)\n"
      result = analyze(nil, files: { "code.rb" => source },
                            sig: { "code.rbs" => "class Box3856R7b\n  attr_accessor flag: FalseClass\nend\n" })
      dumped = result.diagnostics.filter_map do |diagnostic|
        diagnostic.message.delete_prefix("dump_type: ") if diagnostic.message.start_with?("dump_type")
      end

      expect(dumped).to eq([":rhs_r7 | FalseClass"])
    end

    # Round 7 (Nit 5b) — `<=`/`>=` are comparisons, not setters: a declared `<=` returning a
    # never-falsey type carries proof like any other declared call.
    it "drops the fallback behind a declared `<=` call" do
      source = "c3856r7 = Cmp3856R7.new\n" \
               "dump_type((c3856r7 <= 1) || :fb_r7le)\n"
      result = analyze(nil, files: { "code.rb" => source },
                            sig: { "code.rbs" => "class Cmp3856R7\n  def <=: (Integer) -> String\nend\n" })
      dumped = result.diagnostics.filter_map do |diagnostic|
        diagnostic.message.delete_prefix("dump_type: ") if diagnostic.message.start_with?("dump_type")
      end

      expect(dumped).to eq(["String"])
    end

    it "keeps the fallback behind a class-body-bound value" do
      expect(dumped_types("v3856m4 = class C3856M4; 1; end\ndump_type(v3856m4 || :fallback)\n"))
        .to eq(["1 | :fallback"])
    end
  end

  # The HashShape per-pair fold (`try_hash_shape_block_fold`) types each pair's block from the call's entry
  # scope, one pair at a time, and assembles an exact shape. Two runtime behaviours break that model, and each
  # declined case below is paired with the fold it must leave alone.
  describe "HashShape per-pair fold declines", type: :runner do
    def dumped_types(source)
      result = analyze(%(require "rigor/testing"\ninclude Rigor::Testing\n#{source}))
      result.diagnostics.filter_map do |diagnostic|
        diagnostic.message.delete_prefix("dump_type: ") if diagnostic.message.start_with?("dump_type")
      end
    end

    # `count` dumps, each the dispatcher's `Hash` nominal rather than a folded shape: `Hash[K, V]` for the
    # non-bang forms, the bare `Hash` the bang forms' `-> self` projects. The count is part of the assertion:
    # `all` alone passes a fixture whose dumps went missing.
    def all_declined(count) = match(Array.new(count) { match(/\AHash(\[|\z)/) })

    # Every error-severity rule plus the always-truthy / always-falsey family: what a wrong exact shape
    # reports on correct code.
    def reported_rules(source)
      result = analyze(%(require "rigor/testing"\ninclude Rigor::Testing\n#{source}))
      result.diagnostics.filter_map do |diagnostic|
        diagnostic.rule if diagnostic.severity == :error || diagnostic.rule.to_s.start_with?("flow.")
      end
    end

    # `transform_keys(hash)` renames the keys the mapping names and hands only the rest to the block; the fold
    # never read the argument, so it answered the block's keys for every pair.
    describe "a transform_keys mapping-hash argument" do
      it "declines instead of ignoring the mapping" do
        # Runtime `{ z: 1, b: 2 }`; the fold answered `{ a: 1, b: 2 }`.
        expect(dumped_types(<<~RUBY)).to all_declined(1)
          dump_type({ a: 1, b: 2 }.transform_keys({ a: :z }) { |k| k })
        RUBY
      end

      it "no longer reports a nil receiver on the renamed key" do
        # THE REPORTED HAZARD: `r[:z]` read `nil` off the unrenamed shape, so `+` fired on correct code.
        expect(reported_rules(<<~RUBY)).to be_empty
          r = { a: 1, b: 2 }.transform_keys({ a: :z }) { |k| k }
          r[:z] + 1
        RUBY
      end

      it "declines the bang form and the &:symbol block alike" do
        # Runtime `{ z: 1, b: 2 }` and `{ z: 1, "b" => 2 }`.
        expect(dumped_types(<<~RUBY)).to all_declined(2)
          h = { a: 1, b: 2 }
          dump_type(h.transform_keys!({ a: :z }) { |k| k })
          dump_type({ a: 1, b: 2 }.transform_keys({ a: :z }, &:to_s))
        RUBY
      end

      it "still folds a block-only transform_keys" do
        expect(dumped_types(<<~RUBY)).to eq(['{ "a" => 1, "b" => 2 }'])
          dump_type({ a: 1, b: 2 }.transform_keys { |k| k.to_s })
        RUBY
      end
    end

    # `transform_values!` / `transform_keys!` rewrite the receiver pair by pair while they iterate, so a block
    # that reads the receiver sees the pairs already rewritten; the fold typed every pair against the pre-call
    # shape. The non-bang forms build a new hash and leave the receiver alone, so they keep the exact fold.
    # The gate is `Inference::ReceiverBlindBlock`; its own spec covers each carrier and node kind.
    describe "an in-place transform whose block reads the receiver" do
      it "declines transform_values! when the block reads the receiver's local" do
        # Runtime `{ x: 2, y: 4 }`: the second pair reads the rewritten `h[:x] == 2`. The fold answered
        # `{ x: 2, y: 3 }`.
        expect(dumped_types(<<~RUBY)).to all_declined(1)
          h = { x: 1, y: 2 }
          dump_type(h.transform_values! { |e| h[:x] + e })
        RUBY
      end

      it "no longer reports the condition the pre-call shape used to fold" do
        # `r[:y]` is `4` at runtime; the fold's `3` made `r[:y] == 3` always truthy.
        expect(reported_rules(<<~RUBY)).to be_empty
          h = { x: 1, y: 2 }
          r = h.transform_values! { |e| h[:x] + e }
          puts "x" if r[:y] == 3
        RUBY
      end

      it "declines transform_keys! when the block reads the receiver" do
        # Runtime `{ z: 1, w: 2 }`: `:a` is gone by the second pair. The fold answered `{ z: 1, b: 2 }`.
        expect(dumped_types(<<~RUBY)).to all_declined(1)
          h = { a: 1, b: 2 }
          dump_type(h.transform_keys! { |k| k == :a ? :z : (h.key?(:a) ? :b : :w) })
        RUBY
      end

      it "declines when the receiver is read through another local, a container, or a nested block" do
        # The engine does not track which bindings name the same object, so the gate is what the read can
        # carry, not the receiver's own name.
        expect(dumped_types(<<~RUBY)).to all_declined(3)
          g = { x: 1, y: 2 }
          other = g
          dump_type(g.transform_values! { |e| other[:x] + e })
          holder = [{ x: 1, y: 2 }]
          dump_type(holder[0].transform_values! { |e| holder[0][:x] + e })
          n = { x: 1, y: 2 }
          dump_type(n.transform_values! { |e| [1].map { n[:x] }.first + e })
        RUBY
      end

      it "declines an instance-variable and a global-variable receiver" do
        expect(dumped_types(<<~RUBY)).to all_declined(2)
          def run
            @h = { x: 1, y: 2 }
            dump_type(@h.transform_values! { |e| @h[:x] + e })
          end
          $h = { x: 1, y: 2 }
          dump_type($h.transform_values! { |e| $h[:x] + e })
        RUBY
      end

      it "declines when the receiver is read through a constant" do
        # Runtime `{ x: 2, y: 4 }` for the first two: `E` and `M::TABLE` name the hash being rewritten. The third
        # stores `F` into itself, so each value is the rewritten hash, never the pre-call `{ x: 1, y: 2 }`.
        expect(dumped_types(<<~RUBY)).to all_declined(3)
          E = { x: 1, y: 2 }
          h = E
          dump_type(h.transform_values! { |e| E[:x] + e })
          F = { x: 1, y: 2 }
          f = F
          dump_type(f.transform_values! { |e| F })
          module M
            TABLE = { x: 1, y: 2 }
            def self.run
              t = TABLE
              dump_type(t.transform_values! { |e| M::TABLE[:x] + e })
            end
          end
        RUBY
      end

      it "no longer reports the condition a constant read used to fold" do
        expect(reported_rules(<<~RUBY)).to be_empty
          E = { x: 1, y: 2 }
          h = E
          r = h.transform_values! { |e| E[:x] + e }
          puts "x" if r[:y] == 3
        RUBY
      end

      it "declines when the receiver is read through a bound method or a value-pinned Hash nominal" do
        # `m` is `Method<{ x: 1, y: 2 }#[]>`, and `other` is `Hash[:x | :y, 1 | 2]`: both carry the pre-call
        # contents of the object being rewritten. Runtime `{ x: 2, y: 4 }` and `{ x: 11, y: 112 }`.
        expect(dumped_types(<<~RUBY)).to all_declined(2)
          h = { x: 1, y: 2 }
          m = h.method(:[])
          dump_type(h.transform_values! { |e| m.call(:x) + e })
          g = { x: 1, y: 2 }
          other = g.then { it }
          dump_type(g.transform_values! { |e| other[:x] * 10 + e })
        RUBY
      end

      it "declines when the block reaches the receiver through a method call" do
        # Runtime `{ x: 2, y: 4 }` for each: `Registry.store` and `tbl` return the hash being rewritten.
        expect(dumped_types(<<~RUBY)).to all_declined(2)
          module Registry
            STORE = { x: 1, y: 2 }
            def self.store = STORE
          end
          dump_type(Registry.store.transform_values! { |e| Registry.store[:x] + e })
          TBL = { x: 1, y: 2 }
          def tbl = TBL
          dump_type(tbl.transform_values! { |e| tbl[:x] + e })
        RUBY
      end

      it "no longer reports the condition a method-call read used to fold" do
        expect(reported_rules(<<~RUBY)).to be_empty
          module Registry
            STORE = { x: 1, y: 2 }
            def self.store = STORE
          end
          r = Registry.store.transform_values! { |e| Registry.store[:x] + e }
          puts "3" if r[:y] == 3
        RUBY
      end

      it "orders a transform_keys! fold the way the in-place rewrite leaves the pairs" do
        # CRuby stores a new key that names an old key not yet reached in that old key's slot, so the bang form
        # ends `{ c: 2, a: 1, b: 3 }` while the non-bang form builds `{ a: 1, c: 2, b: 3 }`.
        expect(dumped_types(<<~RUBY)).to eq(["{ c: 2, a: 1, b: 3 }", "{ b: 1, z: 2, c: 3 }", "{ a: 1, c: 2, b: 3 }"])
          h = { a: 1, b: 2, c: 3 }
          dump_type(h.transform_keys! { |k| k == :b ? :c : (k == :c ? :b : k) })
          g = { a: 1, b: 2, c: 3 }
          dump_type(g.transform_keys! { |k| k == :a ? :b : (k == :b ? :z : k) })
          dump_type({ a: 1, b: 2, c: 3 }.transform_keys { |k| k == :b ? :c : (k == :c ? :b : k) })
        RUBY
      end

      it "reads the first key the in-place rewrite leaves, not the first key iterated" do
        # `r.keys.first` is `:c` at runtime. The iteration order answered `:a`, so `r.keys.first == :a` was
        # reported always truthy on correct code.
        expect(dumped_types(<<~RUBY)).to eq([":c"])
          h = { a: 1, b: 2, c: 3 }
          r = h.transform_keys! { |k| k == :b ? :c : (k == :c ? :b : k) }
          dump_type(r.keys.first)
        RUBY
      end

      it "still folds the non-bang transform_values reading its receiver" do
        # Runtime `{ x: 2, y: 3 }`: the receiver is not rewritten, so every pair reads `h[:x] == 1`.
        expect(dumped_types(<<~RUBY)).to eq(["{ x: 2, y: 3 }"])
          h = { x: 1, y: 2 }
          dump_type(h.transform_values { |e| h[:x] + e })
        RUBY
      end

      it "still folds an in-place transform whose block reads no hash contents" do
        expect(dumped_types(<<~RUBY)).to eq(["{ x: 3, y: 6 }", "{ x: 2, y: 3 }", "{ x: 2, y: 3 }", "{ x: 2, y: 3 }"])
          factor = 3
          f = { x: 1, y: 2 }
          dump_type(f.transform_values! { |e| e * factor })
          g = { x: 1, y: 2 }
          dump_type(g.transform_values!(&:succ))
          h = { x: 1, y: 2 }
          dump_type(h.transform_values! { |h| h + 1 })
          i = { x: 1, y: 2 }
          dump_type(i.transform_values! { it + 1 })
        RUBY
      end

      it "still folds when a nested block parameter shadows the receiver, or a call is rooted at a literal" do
        # The nested `|n|` is declared inside the block tree (Prism depth 0 there), so it is not the outer `n`.
        expect(dumped_types(<<~RUBY)).to eq(["{ x: 2, y: 3 }", "{ a: 1, other: 2 }"])
          n = { x: 1, y: 2 }
          dump_type(n.transform_values! { |e| [e].map { |n| n + 1 }.first })
          k = { a: 1, b: 2 }
          dump_type(k.transform_keys! { |key| %i[a].include?(key) ? key : :other })
        RUBY
      end
    end
  end

  # The Tuple / `Constant<Range>` per-element fold (`try_per_element_block_fold`) runs the block once per
  # position and reads only the block. `find(ifnone)` / `detect(ifnone)` answer `ifnone.call` when no position
  # matches, so a walk that decided "no match" answered `nil` for a call the runtime answers the fallback for.
  describe "Tuple per-element fold declines an argument", type: :runner do
    def dumped_types(source)
      result = analyze(%(require "rigor/testing"\ninclude Rigor::Testing\n#{source}))
      result.diagnostics.filter_map do |diagnostic|
        diagnostic.message.delete_prefix("dump_type: ") if diagnostic.message.start_with?("dump_type")
      end
    end

    # Every error-severity rule plus the always-truthy / always-falsey family: what a wrong `nil` reports on
    # correct code.
    def reported_rules(source)
      result = analyze(%(require "rigor/testing"\ninclude Rigor::Testing\n#{source}))
      result.diagnostics.filter_map do |diagnostic|
        diagnostic.rule if diagnostic.severity == :error || diagnostic.rule.to_s.start_with?("flow.")
      end
    end

    it "no longer reports a nil receiver on find's ifnone fallback" do
      # THE REPORTED HAZARD: runtime `0`; the fold answered `nil`, so `+` fired on correct code.
      expect(reported_rules(<<~RUBY)).to be_empty
        r = [1, 2].find(-> { 0 }) { |e| e > 5 }
        r + 1
      RUBY
    end

    it "answers the RBS projection instead of the walk's nil" do
      # `find` is `[T] (_NotFound[T] ifnone) { … } -> (Elem | T)`. The argument binding does not read `T` out of
      # the `_NotFound[T]` interface, so the fallback arm is `Dynamic[top]`.
      expect(dumped_types(<<~RUBY)).to eq(["1 | 2 | Dynamic[top]"])
        dump_type([1, 2].find(-> { 0 }) { |e| e > 5 })
      RUBY
    end

    it "no longer folds a comparison against the fallback to always-falsey" do
      # Runtime `:none`, so the branch runs.
      expect(reported_rules(<<~RUBY)).to be_empty
        r = [1, 2].find(-> { :none }) { |e| e > 5 }
        puts "missing" if r == :none
      RUBY
    end

    it "declines detect, a Constant<Range> receiver and a &:symbol block alike" do
      # Runtime `0` every time. The `&:nil?` block takes the fold's symbol path rather than the block-body one.
      expect(reported_rules(<<~RUBY)).to be_empty
        d = [1, 2].detect(proc { 0 }) { |e| e > 5 }
        d + 1
        g = (1..3).find(-> { 0 }) { |e| e > 5 }
        g + 1
        h = (1..3).detect(-> { 0 }) { |e| e > 5 }
        h + 1
        s = [1, 2].find(-> { 0 }, &:nil?)
        s + 1
      RUBY
    end

    it "still reports the nil a block-only find answers on no match" do
      # The positive control for the silent examples above: without a fallback the runtime answer is `nil`.
      expect(reported_rules(<<~RUBY)).to eq(["call.undefined-method"])
        r = [1, 2].find { |e| e > 5 }
        r + 1
      RUBY
    end

    it "still folds a block-only find and detect, matched or not" do
      expect(dumped_types(<<~RUBY)).to eq(%w[nil 2 2])
        dump_type([1, 2].find { |e| e > 5 })
        dump_type([1, 2].find { |e| e > 1 })
        dump_type((1..3).detect { |e| e > 1 })
      RUBY
    end

    it "folds find_all and collect_concat per position and keeps the undecided floor on find_all" do
      expect(dumped_types(<<~RUBY)).to eq(["[2, 3]", "[1, 10, 2, 20]", "Array[1 | 2]"])
        dump_type([1, 2, 3].find_all { |n| n > 1 })
        dump_type([1, 2].collect_concat { |n| [n, n * 10] })
        seen = 0
        dump_type([1, 2].find_all { |e| seen += 1; seen == 2 })
      RUBY
    end
  end

  describe "control flow (Slice 3 phase 1)" do
    let(:tracer) { Rigor::Inference::FallbackTracer.new }

    it "types IfNode as the union of its then-branch and else-branch" do
      type = scope.type_of(parse_expression("if cond; 1; else; 2; end"))
      expected = Rigor::Type::Combinator.union(
        Rigor::Type::Combinator.constant_of(1),
        Rigor::Type::Combinator.constant_of(2)
      )

      expect(type).to eq(expected)
    end

    it "includes Constant<nil> in the IfNode union when there is no else branch" do
      type = scope.type_of(parse_expression("if cond; 1; end"))
      expected = Rigor::Type::Combinator.union(
        Rigor::Type::Combinator.constant_of(1),
        Rigor::Type::Combinator.constant_of(nil)
      )

      expect(type).to eq(expected)
    end

    it "unions through elsif chains" do
      type = scope.type_of(parse_expression("if a; 1; elsif b; 2; else; 3; end"))
      expected = Rigor::Type::Combinator.union(
        Rigor::Type::Combinator.constant_of(1),
        Rigor::Type::Combinator.constant_of(2),
        Rigor::Type::Combinator.constant_of(3)
      )

      expect(type).to eq(expected)
    end

    it "types UnlessNode using its else_clause field" do
      type = scope.type_of(parse_expression("unless cond; 1; else; 2; end"))
      expected = Rigor::Type::Combinator.union(
        Rigor::Type::Combinator.constant_of(1),
        Rigor::Type::Combinator.constant_of(2)
      )

      expect(type).to eq(expected)
    end

    it "short-circuits AndNode on a Constant-truthy left to the right operand (v0.0.6)" do
      # `1 && 2` — `1` is truthy, so the value of the expression is `2`.
      type = scope.type_of(parse_expression("1 && 2"))
      expect(type).to eq(Rigor::Type::Combinator.constant_of(2))
    end

    it "short-circuits OrNode on a Constant-truthy left to the left operand (v0.0.6)" do
      # `1 || 2` — `1` is truthy, so `||` returns `1`.
      type = scope.type_of(parse_expression("1 || 2"))
      expect(type).to eq(Rigor::Type::Combinator.constant_of(1))
    end

    it "still unions both operands when the AndNode left is non-Constant" do
      type = scope.type_of(parse_expression("x && 2"))
      expect(type).to be_a(Rigor::Type::Union)
    end

    it "strips the left operand's nil on the OrNode short-circuit edge" do
      # `s || 7` yields `s` only when `s` is truthy, so a `String?` left
      # can never contribute `nil` to the value of the `||` — the falsey
      # constituent hands off to the right operand. Mirrors the scope-side
      # `StatementEvaluator#eval_and_or`; before this fix `type_of_and_or`
      # unioned the raw (un-narrowed) left type, re-admitting the stripped
      # `nil` and leaking it back into the enclosing method's return type.
      nullable_string = Rigor::Type::Combinator.union(
        Rigor::Type::Combinator.nominal_of("String"),
        Rigor::Type::Combinator.constant_of(nil)
      )
      bound = scope.with_local(:s, nullable_string)
      type = bound.type_of(parse_expression("s || 7", scopes: [[:s]]))

      expect(type).to eq(
        Rigor::Type::Combinator.union(
          Rigor::Type::Combinator.nominal_of("String"),
          Rigor::Type::Combinator.constant_of(7)
        )
      )
    end

    it "strips the left operand's truthy constituents on the AndNode short-circuit edge" do
      # `s && 7` yields `s` only when `s` is falsey, so a `String?` left contributes only its `nil` (the `String` part
      # hands off to `7`).
      nullable_string = Rigor::Type::Combinator.union(
        Rigor::Type::Combinator.nominal_of("String"),
        Rigor::Type::Combinator.constant_of(nil)
      )
      bound = scope.with_local(:s, nullable_string)
      type = bound.type_of(parse_expression("s && 7", scopes: [[:s]]))

      expect(type).to eq(
        Rigor::Type::Combinator.union(
          Rigor::Type::Combinator.constant_of(nil),
          Rigor::Type::Combinator.constant_of(7)
        )
      )
    end

    it "types CaseNode as the union of every when body and the else clause" do
      source = "case x; when 1; :a; when 2; :b; else; :c; end"
      type = scope.type_of(parse_expression(source))
      expected = Rigor::Type::Combinator.union(
        Rigor::Type::Combinator.constant_of(:a),
        Rigor::Type::Combinator.constant_of(:b),
        Rigor::Type::Combinator.constant_of(:c)
      )

      expect(type).to eq(expected)
    end

    it "stops at the first definitely-matching `when` (Constant subject, Class pattern)" do
      type = scope.type_of(parse_expression("case 1; when Integer; :int; when String; :str; else; :other; end"))

      expect(type).to eq(Rigor::Type::Combinator.constant_of(:int))
    end

    it "unions prior `:maybe` branches with the first definitely-matching `when`" do
      # rand(10) -> Integer (always-yes against `Integer`). Prior `when 0` is `:maybe` (Integer might be 0), so the
      # result includes both bodies but stops before reaching the else.
      type = scope.type_of(parse_expression("case rand(10); when 0; :zero; when Integer; :int; else; :other; end"))

      expected = Rigor::Type::Combinator.union(
        Rigor::Type::Combinator.constant_of(:zero),
        Rigor::Type::Combinator.constant_of(:int)
      )
      expect(type).to eq(expected)
    end

    it "drops a definitely-no `when` and selects the next definitely-yes branch" do
      type = scope.type_of(parse_expression("case :a; when :z; 1; when :a; 2; when :b; 3; end"))

      expect(type).to eq(Rigor::Type::Combinator.constant_of(2))
    end

    it "falls through to the else clause when every `when` is definitely-no" do
      type = scope.type_of(parse_expression("case :z; when :a; 1; when :b; 2; else; :fallback; end"))

      expect(type).to eq(Rigor::Type::Combinator.constant_of(:fallback))
    end

    it "treats a multi-condition `when a, b` as `:yes` when any condition is `:yes`" do
      type = scope.type_of(parse_expression("case 5; when 1, 2; :low; when 5, 10; :mid; else; :other; end"))

      expect(type).to eq(Rigor::Type::Combinator.constant_of(:mid))
    end

    it "types BeginNode/RescueNode as the union of the body and rescue chain" do
      source = "begin; 1; rescue ArgumentError; 2; rescue; 3; end"
      type = scope.type_of(parse_expression(source))
      expected = Rigor::Type::Combinator.union(
        Rigor::Type::Combinator.constant_of(1),
        Rigor::Type::Combinator.constant_of(2),
        Rigor::Type::Combinator.constant_of(3)
      )

      expect(type).to eq(expected)
    end

    it "uses the else clause as the begin's primary value when no exception fires" do
      source = "begin; 1; rescue; 2; else; :ok; end"
      type = scope.type_of(parse_expression(source))
      expected = Rigor::Type::Combinator.union(
        Rigor::Type::Combinator.constant_of(:ok),
        Rigor::Type::Combinator.constant_of(2)
      )

      expect(type).to eq(expected)
    end

    it "types `expr rescue fallback` as the union of both expressions" do
      type = scope.type_of(parse_expression("foo rescue 42"))

      expect(type.describe).to include("42")
    end

    it "types ReturnNode/BreakNode/NextNode/RetryNode as Bot" do
      bot = Rigor::Type::Combinator.bot

      expect(scope.type_of(parse_expression("return 1"))).to equal(bot)
      expect(scope.type_of(parse_expression("loop { break 1 }").block.body.body.first)).to equal(bot)
      expect(scope.type_of(parse_expression("loop { next 1 }").block.body.body.first)).to equal(bot)
    end

    it "collapses Bot under union (return inside an if branch is absorbed)" do
      type = scope.type_of(parse_expression("if cond; return; else; 7; end"))

      expect(type).to eq(Rigor::Type::Combinator.constant_of(7))
    end

    it "types YieldNode as Dynamic[Top]" do
      def_node = parse_expression("def foo; yield(1); end")
      yield_node = def_node.body.body.first

      expect(scope.type_of(yield_node, tracer: tracer)).to equal(Rigor::Type::Combinator.untyped)
      expect(tracer).to be_empty
    end

    it "types WhileNode and UntilNode as Constant<nil>" do
      while_type = scope.type_of(parse_expression("while cond; 1; end"))
      until_type = scope.type_of(parse_expression("until cond; 1; end"))

      expect(while_type.value).to be_nil
      expect(until_type.value).to be_nil
    end

    it "types LambdaNode as Nominal[Proc]" do
      type = scope.type_of(parse_expression("-> { 42 }"))

      expect(type.class_name).to eq("Proc")
    end

    it "types static integer RangeNode as Constant[Range]" do
      type = scope.type_of(parse_expression("(1..10)"))

      expect(type).to eq(Rigor::Type::Combinator.constant_of(1..10))
    end

    it "keeps dynamic RangeNode as Nominal[Range]" do
      type = scope.type_of(parse_expression("(start..10)"))

      expect(type.class_name).to eq("Range")
    end

    it "types static string RangeNode as Constant<Range>" do
      type = scope.type_of(parse_expression('("a".."z")'))

      expect(type).to eq(Rigor::Type::Combinator.constant_of("a".."z"))
    end

    it "types static Float RangeNode as Constant<Range>" do
      type = scope.type_of(parse_expression("(1.5..2.5)"))

      expect(type).to eq(Rigor::Type::Combinator.constant_of(1.5..2.5))
    end

    # Ruby raises `ArgumentError: bad value for range` building these at runtime; the analyzer must
    # decline the fold rather than crash (issue #2070).
    ["(1..\"a\")", "(\"a\"..1)", "(1...\"a\")"].each do |source|
      it "does not fold the unbuildable range #{source} to a Constant" do
        type = scope.type_of(parse_expression(source))

        expect(type).not_to be_a(Rigor::Type::Constant)
        expect(type).to eq(
          Rigor::Type::Combinator.nominal_of(
            "Range",
            type_args: [Rigor::Type::Combinator.union(Rigor::Type::Combinator.nominal_of("Integer"),
                                                      Rigor::Type::Combinator.nominal_of("String"))]
          )
        )
      end
    end

    # Guard: passes with or without the rescue.
    it "still folds the valid endless static range and leaves an explicit nil endpoint as before" do
      expect(scope.type_of(parse_expression("(1.0..)"))).to eq(Rigor::Type::Combinator.constant_of(1.0..))
      expect(scope.type_of(parse_expression("(1.0..nil)")).class_name).to eq("Range")
    end

    it "types exclusive static integer RangeNode as Constant<Range>" do
      type = scope.type_of(parse_expression("(1...5)"))

      expect(type).to eq(Rigor::Type::Combinator.constant_of(1...5))
    end

    it "folds a RangeNode whose bounds TYPE as Constant into Constant<Range>" do
      # `n` is pinned to a constant by an enclosing binding; the bound is a LocalVariableReadNode, not a literal
      # IntegerNode, so the fold has to consult the evaluated bound type (fact2 chain).
      type = scope.with_local(:n, Rigor::Type::Combinator.constant_of(5))
                  .type_of(parse_expression("(1..n)", scopes: [[:n]]))

      expect(type).to eq(Rigor::Type::Combinator.constant_of(1..5))
    end

    it "keeps a RangeNode with a non-constant bound as Range[T]" do
      type = scope.with_local(:m, Rigor::Type::Combinator.nominal_of("Integer"))
                  .type_of(parse_expression("(1..m)", scopes: [[:m]]))

      expect(type.class_name).to eq("Range")
      expect(type.type_args.first).to eq(Rigor::Type::Combinator.nominal_of("Integer"))
    end

    it "falls back to a bare Range with no type_args when neither endpoint contributes a typable shape" do
      type = scope.with_local(:a, Rigor::Type::Combinator.untyped)
                  .with_local(:b, Rigor::Type::Combinator.untyped)
                  .type_of(parse_expression("(a..b)", scopes: [%i[a b]]))

      expect(type.class_name).to eq("Range")
      expect(type.type_args).to be_empty
    end

    it "derives the Integer element type from a Type::IntegerRange-typed endpoint" do
      type = scope.with_local(:n, Rigor::Type::Combinator.integer_range(1, 10))
                  .type_of(parse_expression("(n..20)", scopes: [[:n]]))

      expect(type.class_name).to eq("Range")
      expect(type.type_args.first).to eq(Rigor::Type::Combinator.nominal_of("Integer"))
    end

    it "types non-interpolated RegularExpressionNode as Constant<Regexp> (v0.0.7)" do
      type = scope.type_of(parse_expression("/foo/"))

      expect(type).to eq(Rigor::Type::Combinator.constant_of(/foo/))
    end

    it "preserves Regexp options on the lifted Constant (v0.0.7)" do
      type = scope.type_of(parse_expression("/Foo/i"))

      expect(type).to eq(Rigor::Type::Combinator.constant_of(/Foo/i))
    end
  end

  describe "branch elision for expression-position conditionals (v0.0.6)" do
    it "elides the else branch of a ternary on a Constant-truthy predicate" do
      type = scope.type_of(parse_expression('true ? "yes" : nil'))
      expect(type).to eq(Rigor::Type::Combinator.constant_of("yes"))
    end

    it "elides the then branch of a ternary on a Constant-falsey predicate" do
      type = scope.type_of(parse_expression('false ? "yes" : "no"'))
      expect(type).to eq(Rigor::Type::Combinator.constant_of("no"))
    end

    it "elides through a constant-fold predicate (1.even? -> Constant[false])" do
      type = scope.type_of(parse_expression('1.even? ? "even" : "odd"'))
      expect(type).to eq(Rigor::Type::Combinator.constant_of("odd"))
    end

    it "elides the unreachable branch of `unless` on a Constant predicate" do
      type = scope.type_of(parse_expression('"x" unless true'))
      expect(type).to eq(Rigor::Type::Combinator.constant_of(nil))
    end

    it "still unions both branches when the predicate is non-Constant" do
      # `x` is unbound so its type is `Dynamic[Top]`; both branches remain live and the result is the union.
      type = scope.type_of(parse_expression('x ? "yes" : "no"'))
      members = type.members.map(&:value)
      expect(members).to contain_exactly("yes", "no")
    end
  end

  describe "literal-string flow tracking on interpolation (v0.0.9 F)" do
    let(:literal_string) { Rigor::Type::Combinator.literal_string }

    it "lifts a fully literal-bearing interpolation to literal-string" do
      bound = scope.with_local(:name, Rigor::Type::Combinator.constant_of("Alice"))
      node = parse_expression("\"hello \#{name}!\"", scopes: [[:name]])
      expect(bound.type_of(node)).to eq(literal_string)
    end

    it "lifts an interpolation whose embedded type is itself literal-string" do
      bound = scope.with_local(:greeting, literal_string)
      node = parse_expression("\"prefix-\#{greeting}-suffix\"", scopes: [[:greeting]])
      expect(bound.type_of(node)).to eq(literal_string)
    end

    it "lifts when the embedded part is non-empty-literal-string (literal-bearing intersection)" do
      nels = Rigor::Type::Combinator.non_empty_literal_string
      bound = scope.with_local(:greeting, nels)
      node = parse_expression("\"hi \#{greeting}!\"", scopes: [[:greeting]])
      expect(bound.type_of(node)).to eq(literal_string)
    end

    it "widens to plain Nominal[String] when any embedded part is non-literal" do
      bound = scope.with_local(:user, Rigor::Type::Combinator.nominal_of("String"))
      node = parse_expression("\"hello \#{user}!\"", scopes: [[:user]])
      type = bound.type_of(node)
      expect(type).to be_a(Rigor::Type::Nominal)
      expect(type.class_name).to eq("String")
    end

    it "widens when an embedded part is a non-String value" do
      bound = scope.with_local(:n, Rigor::Type::Combinator.constant_of(42))
      node = parse_expression("\"\#{n}\"", scopes: [[:n]])
      type = bound.type_of(node)
      expect(type).to be_a(Rigor::Type::Nominal)
      expect(type.class_name).to eq("String")
    end

    it "lifts when every member of a Union embedded type is literal-bearing" do
      union = Rigor::Type::Combinator.union(
        Rigor::Type::Combinator.constant_of("a"),
        Rigor::Type::Combinator.constant_of("b")
      )
      bound = scope.with_local(:tag, union)
      node = parse_expression("\"<\#{tag}>\"", scopes: [[:tag]])
      expect(bound.type_of(node)).to eq(literal_string)
    end
  end

  describe "per-element block fold over Constant<Range> receivers (v0.0.6 phase 2)" do
    it "folds `.map` over a small inclusive Constant<Range> to a per-position Tuple" do
      type = scope.type_of(parse_expression("(1..3).map { |i| i * 2 }"))
      expect(type).to be_a(Rigor::Type::Tuple)
      expect(type.elements.map(&:value)).to eq([2, 4, 6])
    end

    it "folds `.select` over a small exclusive Constant<Range>, dropping non-matching positions" do
      type = scope.type_of(parse_expression("(1...4).select { |i| i.odd? }"))
      expect(type).to be_a(Rigor::Type::Tuple)
      expect(type.elements.map(&:value)).to eq([1, 3])
    end

    it "declines (falls back to the nominal Array carrier) above the per-element range cap" do
      type = scope.type_of(parse_expression("(1..20).map { |i| i * 2 }"))
      expect(type.describe).to eq("Array[Integer]")
    end

    it "binds the block parameter to the endpoints' class above the cap, not Dynamic" do
      expect(scope.type_of(parse_expression("(1..10).map { |n| n + 1 }")).describe).to eq("Array[Integer]")
      expect(scope.type_of(parse_expression('("a".."k").map { |s| s.upcase }')).describe).to eq("Array[String]")
    end
  end

  # Issue #520 — Ruby defines the value of an attribute / index assignment as the RHS object itself,
  # whatever the writer method returns. `Hash#[]=`'s declared V made `h[k] = true` read Dynamic on an
  # untyped hash.
  describe "attribute / index assignment value semantics" do
    def writer_call_type(source, method_name)
      root = Prism.parse(source).value
      index = Rigor::Inference::ScopeIndexer.index(root, default_scope: scope)
      write = nil
      Rigor::Source::NodeWalker.each(root) { |n| write = n if n.is_a?(Prism::CallNode) && n.name == method_name }
      index[write].type_of(write)
    end

    it "types `h[k] = v` as the RHS, not the writer's declared return" do
      # Inside the def, `h` is an untyped parameter; the write's value is still the RHS constant.
      type = writer_call_type("def f(h)\n  h[:k] = true\nend\n", :[]=)
      expect(type.describe).to eq("true")
    end

    it "types `x.attr = v` as the RHS" do
      type = writer_call_type("def f(x)\n  x.size = 42\nend\n", :size=)
      expect(type.describe).to eq("42")
    end

    it "leaves index READS on the dispatch result (control)" do
      type = scope.type_of(parse_expression("[1, 2][0]"))
      expect(type.describe).to eq("1")
    end
  end

  # Issues #518 / #519 — optional receivers. `&.` is not a plain call (the nil arm's method never runs,
  # and the skip produces nil), and a plain call on `T | nil` must not lose T's answer to the nil arm's
  # veto of the union dispatch.
  describe "optional receivers and safe navigation" do
    let(:project_scope) { Rigor::Scope.empty(environment: Rigor::Environment.for_project) }

    def type_description(source)
      project_scope.type_of(parse_expression(source)).describe(:short)
    end

    it "types `x&.m` by dispatching on the nil-stripped receiver and unioning the skip's nil back (#518)" do
      # NilClass has no `upcase`, so the plain-call union dispatch declined this to Dynamic[top].
      expect(type_description('(rand < 0.5 ? "abc" : nil)&.upcase')).to eq('"ABC"?')
    end

    it "does not fold the nil arm's own method as if `&.` called it (#518)" do
      # As a plain call, NilClass#to_s -> "" joined the union and the runtime's nil was missing:
      # the expression read `"" | "abc"` while `nil&.to_s` is nil.
      expect(type_description('(rand < 0.5 ? "abc" : nil)&.to_s')).to eq('"abc"?')
    end

    it "types a call on a receiver that IS nil as the statically-skipped nil" do
      expect(type_description("nil&.upcase")).to eq("nil")
    end

    it "adds no phantom nil when the receiver cannot be nil" do
      expect(type_description('"a"&.upcase')).to eq('"A"')
    end

    it "retries a plain call on the non-nil fragment when the nil arm vetoed the union dispatch (#519)" do
      # The value describes the path that returns; the nil path raising is possible-nil-receiver's job.
      expect(type_description('(rand < 0.5 ? "abc" : nil).upcase')).to eq('"ABC"')
    end

    it "keeps full-union dispatch for a method every member defines (control)" do
      expect(type_description('(rand < 0.5 ? "abc" : nil).to_s')).to eq('"" | "abc"')
    end
  end

  # Issue #525 — a `Line = Struct.new(...) do ... end` value is a StructInstance carrier whose
  # block-def methods are discovered under "Line"; the discovered and user-inference tiers accept the
  # named member carriers as receivers, so those methods resolve with the carrier itself as `self`.
  describe "struct-factory block-def resolution" do
    def statement_type(source, statement_index)
      root = Prism.parse(source).value
      index = Rigor::Inference::ScopeIndexer.index(root, default_scope: scope)
      node = root.statements.body[statement_index]
      index[node].type_of(node)
    end

    let(:factory_source) do
      "Line = Struct.new(:text, :indent) do\n  def describe\n    \"line\"\n  end\nend\n"
    end

    it "infers a block-def method's return on the struct-instance carrier" do
      type = statement_type("#{factory_source}Line.new(\"a\", 2).describe\n", 1)
      expect(type.describe).to eq('"line"')
    end

    it "keeps member reads projecting on the same carrier (control)" do
      type = statement_type("#{factory_source}Line.new(\"a\", 2).text\n", 1)
      expect(type.describe).to eq('"a"')
    end

    it "stays fail-soft for a method the factory never defines (control)" do
      type = statement_type("#{factory_source}Line.new(\"a\", 2).missing\n", 1)
      expect(type.describe(:short)).to eq("Dynamic[top]")
    end
  end

  # Issue #533 — `x.send(:selector)` with a literal symbol is statically `x.selector` and resolves
  # through the same tiers; `alias_method :new, :old` mirrors the `alias` keyword into the discovered
  # tables with the original def node for return inference.
  describe "literal send and alias_method resolution" do
    def program_type(source, statement_index)
      root = Prism.parse(source).value
      index = Rigor::Inference::ScopeIndexer.index(root, default_scope: scope)
      node = root.statements.body[statement_index]
      index[node].type_of(node)
    end

    let(:box_source) do
      "class Box\n  def open\n    \"contents\"\n  end\n\n  private\n\n  def secret\n    42\n  end\nend\n"
    end

    it "resolves send with a literal selector through the direct-call tiers, private included" do
      expect(program_type("#{box_source}Box.new.send(:open)\n", 1).describe).to eq('"contents"')
      expect(program_type("#{box_source}Box.new.send(:secret)\n", 1).describe).to eq("42")
      expect(scope.type_of(parse_expression('"abc".send(:upcase)')).describe).to eq('"ABC"')
    end

    it "declines a variable selector and an unknown method (fail-soft controls)" do
      variable = program_type("#{box_source}name = :open\nBox.new.send(name)\n", 2)
      expect(variable.describe(:short)).to eq("Dynamic[top]")
      expect(program_type("#{box_source}Box.new.send(:missing_method)\n", 1).describe(:short)).to eq("Dynamic[top]")
    end

    # Issue #3080 — `send` reads as its target only where it is `Kernel#send`. A class's own `send` is called like
    # any other method; `__send__` and `public_send` keep the reading.
    describe "on a receiver whose class defines its own `send`" do
      let(:mailer_source) do
        "class Mailer\n  def send(message, flags) = message.size + flags\n  def hello(x) = x.to_s\nend\n"
      end

      it "calls the class's own `send`" do
        expect(program_type("#{mailer_source}Mailer.new.send(:hello, 0)\n", 1).describe).to eq("5")
      end

      it "calls a `send` inherited from a project superclass" do
        source = "class Base\n  def send(message, flags) = message.size + flags\nend\n" \
                 "class Sub < Base\n  def hello(x) = x.to_s\nend\nSub.new.send(:hello, 0)\n"
        expect(program_type(source, 2).describe).to eq("5")
      end

      it "calls a `send` from an included module" do
        source = "module Sends\n  def send(message, flags) = message.size + flags\nend\n" \
                 "class Inc\n  include Sends\n  def hello(x) = x.to_s\nend\nInc.new.send(:hello, 0)\n"
        expect(program_type(source, 2).describe).to eq("5")
      end

      it "calls a class method `send` on the class object" do
        source = "class Box\n  def self.send(message, flags) = message.size + flags\n  def self.hello(x) = x.to_s\n" \
                 "end\nBox.send(:hello, 0)\n"
        expect(program_type(source, 1).describe).to eq("5")
      end

      # One member with its own `send` is enough: `String#to_s` would answer `String` for the other.
      it "does not read the target off a union with one such member" do
        Dir.mktmpdir do |dir|
          File.write(File.join(dir, "sock.rbs"), "class Sock\n  def send: (Symbol) -> Integer\nend\n")
          rbs_scope = Rigor::Scope.empty(environment: Rigor::Environment.for_project(signature_paths: [dir]))
          root = Prism.parse("x = rand(2).zero? ? Sock.new : \"a\"\nx.send(:to_s)\n").value
          index = Rigor::Inference::ScopeIndexer.index(root, default_scope: rbs_scope)
          node = root.statements.body[1]
          expect(index[node].type_of(node).describe).to eq("Dynamic[top] | Integer")
        end
      end

      # Review round 1 — a class's own RBS `def send:` is the contract, ahead of its source body, as for any other
      # declared method: its return type, its `void`, and a body that only raises do not leak through.
      describe "with both a source `def send` and an RBS `def send:`" do
        def typed_with_rbs(rbs, source, index)
          Dir.mktmpdir do |dir|
            File.write(File.join(dir, "a.rbs"), rbs)
            rbs_scope = Rigor::Scope.empty(environment: Rigor::Environment.for_project(signature_paths: [dir]))
            root = Prism.parse(source).value
            node = root.statements.body[index]
            Rigor::Inference::ScopeIndexer.index(root, default_scope: rbs_scope)[node].type_of(node).describe
          end
        end

        {
          "Integer" => ["(Symbol) -> Integer", "0", "Integer"],
          "void" => ["(Symbol) -> void", "1", "top"],
          "a raising body" => ["(Symbol) -> Integer", "raise(NotImplementedError)", "Integer"]
        }.each do |label, (signature, body, expected)|
          it "answers the declaration over the body (#{label})" do
            rbs = "class Transport\n  def send: #{signature}\nend\n"
            source = "class Transport\n  def send(name) = #{body}\nend\nTransport.new.send(:ping)\n"
            expect(typed_with_rbs(rbs, source, 1)).to eq(expected)
          end
        end

        # Review round 2 — an overload a class adds keeps `Kernel` as the method's `defined_in`, but it is still the
        # class's own `send`; one a reopened `module Kernel` adds is not.
        # The target reading typed `String` (`Over#x`); the overload set answers the call instead.
        it "reads a class's RBS `send` overload as its own `send`" do
          rbs = "class Over\n  def send: (String, Integer) -> Integer | ...\n  def x: (Integer) -> String\nend\n"
          expect(typed_with_rbs(rbs, "Over.new.send(:x, 0)\n", 0)).to eq("Dynamic[top]")
        end

        it "answers a class's RBS `send` overload over its source body" do
          rbs = "class Over\n  def send: (Symbol) -> Integer | ...\nend\n"
          source = "class Over\n  def send(name) = 0\nend\nOver.new.send(:ping)\n"
          expect(typed_with_rbs(rbs, source, 1)).to eq("Integer")
        end

        it "keeps the target reading under an overload a reopened `module Kernel` adds" do
          rbs = "module Kernel\n  def send: (Integer) -> Integer | ...\nend\n"
          expect(typed_with_rbs(rbs, "Object.new.send(:to_s)\n", 0)).to eq("String")
        end

        it "does not read the target through a project subclass of an RBS class declaring `send`" do
          rbs = "class ExtSock\n  def send: (Symbol) -> Integer\nend\n"
          source = "class Mine < ExtSock\n  def hello = \"x\"\nend\nMine.new.send(:hello)\n"
          expect(typed_with_rbs(rbs, source, 1)).to eq("Dynamic[top]")
        end
      end

      it "calls a Data member class's own `send`" do
        source = "D = Data.define(:a) do\n  def send(x) = 1\n  def hello = \"x\"\nend\nD.new(a: 1).send(:hello)\n"
        expect(program_type(source, 1).describe).to eq("1")
      end

      it "calls a Struct member class's own `send`" do
        source = "S = Struct.new(:a) do\n  def send(x) = 1\n  def hello = \"x\"\nend\nS.new(1).send(:hello)\n"
        expect(program_type(source, 1).describe).to eq("1")
      end

      it "keeps reading `__send__` and `public_send` as their target" do
        expect(program_type("#{mailer_source}Mailer.new.__send__(:hello, 0)\n", 1).describe).to eq('"0"')
        expect(program_type("#{mailer_source}Mailer.new.public_send(:hello, 0)\n", 1).describe).to eq('"0"')
      end

      it "keeps reading the genuine `send` as its target (controls)" do
        expect(scope.type_of(parse_expression("Object.new.send(:to_s)")).describe).to eq("String")
        source = "class Plain\n  def hello(x) = x.to_s\nend\nPlain.new.send(:hello, 0)\n"
        expect(program_type(source, 1).describe).to eq('"0"')
      end

      it "dispatches to a `send` an RBS declaration gives the class" do
        Dir.mktmpdir do |dir|
          File.write(File.join(dir, "sock.rbs"),
                     "class Sock\n  def send: (Symbol, Integer) -> Integer\n  def x: (Integer) -> String\nend\n")
          rbs_scope = Rigor::Scope.empty(environment: Rigor::Environment.for_project(signature_paths: [dir]))
          root = Prism.parse("s = Sock.new\ns.send(:x, 0)\n").value
          index = Rigor::Inference::ScopeIndexer.index(root, default_scope: rbs_scope)
          node = root.statements.body[1]
          expect(index[node].type_of(node).describe).to eq("Integer")
        end
      end
    end

    # Issue #3081 — a `return` in `send(:lambda) { … }` leaves only the block where `send` is `Kernel#send`. With
    # the class's own yielding `send`, the block is an ordinary one and its `return` exits the method.
    describe "a `send(:lambda)` block on a class defining its own `send`" do
      def runner_source(header, call, superclass: nil)
        "#{header}class Runner#{" < #{superclass}" if superclass}\n  def f\n    #{call} { return nil }\n    1\n  " \
          "end\nend\nRunner.new.f\n"
      end

      it "credits the block's `return` to the method" do
        source = "class Runner\n  def send(_name) = yield\n  def f\n    send(:lambda) { return nil }\n    1\n  " \
                 "end\nend\nRunner.new.f\n"
        expect(program_type(source, 1).describe).to eq("1?")
      end

      it "credits it when the `send` is inherited from a superclass" do
        source = runner_source("class Base\n  def send(_name) = yield\nend\n", "send(:lambda)", superclass: "Base")
        expect(program_type(source, 2).describe).to eq("1?")
      end

      it "credits it when the `send` comes from an included module" do
        source = "module Yields\n  def send(_name) = yield\nend\nclass Runner\n  include Yields\n  def f\n    " \
                 "send(:lambda) { return nil }\n    1\n  end\nend\nRunner.new.f\n"
        expect(program_type(source, 2).describe).to eq("1?")
      end

      it "keeps `__send__(:lambda)` a barrier even with the class's own `send`" do
        source = "class Runner\n  def send(_name) = yield\n  def f\n    __send__(:lambda) { return nil }\n    1\n  " \
                 "end\nend\nRunner.new.f\n"
        expect(program_type(source, 1).describe).to eq("1")
      end

      it "keeps the genuine `send(:lambda)` a barrier (controls)" do
        expect(program_type(runner_source("", "send(:lambda)"), 1).describe).to eq("1")
        expect(program_type(runner_source("", "Kernel.send(:lambda)"), 1).describe).to eq("1")
        expect(program_type(runner_source("", "self.class.send(:define_method, :g)"), 1).describe).to eq("1")
      end
    end

    it "resolves a call through `alias_method :new, :old` with the original def's return" do
      source = "class I18n\n  def translate(key)\n    key.to_s\n  end\n  " \
               "alias_method :t, :translate\nend\nI18n.new.t(:hello)\n"
      expect(program_type(source, 1).describe).to eq('"hello"')
    end
  end

  # Issue #532 — the attribute compound-write family (`x.attr ||= v` / `&&=` / `+=`), the last
  # genuinely unmodeled value-position constructs the corpus census found. Value semantics mirror the
  # local / ivar / index siblings; scope effects are unchanged (follow-up on the issue).
  describe "attribute compound writes" do
    def statement_type(source, statement_index)
      root = Prism.parse(source).value
      index = Rigor::Inference::ScopeIndexer.index(root, default_scope: scope)
      node = root.statements.body[statement_index]
      index[node].type_of(node)
    end

    let(:struct_source) { "Point = Struct.new(:x)\npt = Point.new(1)\n" }

    it "types `x.attr ||= v` as the union of the truthy read and the RHS" do
      type = statement_type("#{struct_source}pt.x ||= 9\n", 2)
      expect(type.describe(:short)).to include("9")
    end

    it "unions the skipped-call nil into a `&.`-form compound write" do
      type = statement_type("#{struct_source}pt&.x ||= 9\n", 2)
      expect(type.describe(:short)).to include("nil")
    end

    it "keeps an operator write on an unresolved read fail-soft (control)" do
      type = statement_type("def f(o)\n  o.count += 1\nend\n", 0)
      expect(type).not_to be_nil
    end
  end

  # The index compound-write family (`h[k] += v` / `||=` / `&&=`) as an EXPRESSION. Its value is what
  # it stores through `[]=` — `h[k] + v`, `truthy(h[k]) | v`, `falsey(h[k]) | v` — not the rvalue
  # alone. The statement evaluator already computed that; the expression typer answered `v`, so a
  # value position (an argument, a block's tail, a method's tail) disagreed with the statement form.
  describe "index compound writes" do
    def statement_type(source, statement_index)
      root = Prism.parse(source).value
      index = Rigor::Inference::ScopeIndexer.index(root, default_scope: scope)
      node = root.statements.body[statement_index]
      index[node].type_of(node)
    end

    it "types `h[k] += v` as the dispatched `h[k] + v`" do
      expect(statement_type("h = { a: 1 }\nh[:a] += 1\n", 1).describe).to eq("2")
    end

    it "types a tuple slot's `t[i] += v` as the stored sum" do
      expect(statement_type("t = [1, 2]\nt[0] += 5\n", 1).describe).to eq("6")
    end

    it "keeps a truthy slot's current value in `h[k] ||= v`" do
      expect(statement_type("h = { a: \"x\" }\nh[:a] ||= 3\n", 1).describe).to eq('"x" | 3')
    end

    it "keeps a falsey slot's current value in `h[k] &&= v`" do
      # `3?` is `3 | nil`: the `nil` slot survives the `&&=` that does not store.
      expect(statement_type("h = { a: nil }\nh[:a] &&= 3\n", 1).describe).to eq("3?")
    end

    it "reads a `||=` on an untracked slot as the rvalue (the memoization idiom)" do
      # `def self.local(name) = @local_targets[name] ||= new(...)` — nothing wrote `@local_targets` on any
      # path the analyzer saw. The variable rule's ADR-5 optimism; `Dynamic[top] | rhs` skipped the sig.
      # A construction rvalue: on this untracked receiver a literal `7` reads `7 | Dynamic[top]` (#2292).
      expect(scope.type_of(parse_expression("@cache[:k] ||= Object.new")).describe).to eq("Object")
    end

    it "reads the nested memo `(@m ||= {})[key] ||= v` as a construction rvalue's class" do
      # `Effects::Registry.for_configuration`: the receiver is typed, but a non-literal key's slot is not.
      # A construction rvalue: the receiver is no local this body binds, so a literal `7` reads `7 | Dynamic[top]`
      # (#2354).
      expect(scope.type_of(parse_expression("(@m ||= {})[[rand, rand]] ||= Object.new")).describe).to eq("Object")
    end

    it "keeps the rvalue on a local receiver of a scope no body stamped a frame on (#2354)" do
      # No method, class or file frame: the local reads as body-bound, so a literal rvalue stays `1`.
      hash = Rigor::Type::Combinator.nominal_of("Hash", type_args: [Rigor::Type::Combinator.untyped] * 2)
      node = parse_expression("h[:k] ||= 1", scopes: [[:h]])
      expect(scope.with_local(:h, hash).type_of(node).describe).to eq("1")
    end

    it "reads a receiver bound to Dynamic the same way, since its slot is just as untracked" do
      bound = scope.with_ivar(:@cache, Rigor::Type::Combinator.untyped)
      expect(bound.type_of(parse_expression("@cache[:k] ||= Object.new")).describe).to eq("Object")
    end

    it "keeps the slot at a site a block-return pass marked as repeated" do
      # An earlier run of the block may have filled the slot, so its gradual type is no memo's.
      # A construction rvalue: a literal `7` on this untracked receiver reads `7 | Dynamic[top]` marked or not (#2292).
      node = parse_expression("@cache[:k] ||= Object.new")
      bound = scope.with_ivar(:@cache, Rigor::Type::Combinator.untyped).with_repeated_or_writes([node])
      expect(bound.type_of(node).describe).to eq("Dynamic[top] | Object")
    end

    it "keeps the memo reading at an unmarked site of the same text (control)" do
      marked = scope.with_repeated_or_writes([parse_expression("@cache[:k] ||= Object.new")])
      expect(marked.type_of(parse_expression("@cache[:k] ||= Object.new")).describe).to eq("Object")
    end

    it "gives an operator write on an untracked slot no optimistic reading (control)" do
      expect(scope.type_of(parse_expression("@cache[:k] += 1")).describe).to eq("Dynamic[top]")
    end

    it "keeps the untracked slot in a `&&=`, which is no memo (control)" do
      # `@h[:x] &&= "y"` on an absent slot is `nil` at runtime, so the rvalue alone would drop it.
      expect(scope.type_of(parse_expression("@cache[:k] &&= 7")).describe).to eq("7 | Dynamic[top]")
    end

    it "never answers `bot` for a `||= raise` guard on an untracked slot" do
      # `def fetch(k) = @opts[k] ||= raise(KeyError)` returns the slot whenever it is set.
      expect(scope.type_of(parse_expression("@opts[:k] ||= raise(KeyError)")).describe).to eq("Dynamic[top]")
    end

    it "keeps the untracked slot when the rvalue is never truthy" do
      # `@flags[n] ||= false` answers `true` once another method stored `true`; it never stores a truthy value.
      expect(scope.type_of(parse_expression("@flags[:k] ||= false")).describe).to eq("Dynamic[top] | false")
    end

    it "keeps the gradual arm when the read is only partly gradual (control)" do
      # The read is `Dynamic[top]?`, not a lone `Dynamic`: the slot may hold the untyped `x`.
      type = statement_type("x = foo\nh = { a: x, b: nil }\nk = rand.to_s\nh[k] ||= \"s\"\n", 3)
      expect(type.describe).to eq('"s" | Dynamic[top]')
    end

    it "agrees with the statement evaluator's answer for every operator" do
      ["h[:a] += 1", "h[:a] ||= 3", "h[:a] &&= 3"].each do |write|
        root = Prism.parse("h = { a: 1 }\n#{write}\n").value
        node = root.statements.body[1]
        entry = Rigor::Inference::ScopeIndexer.index(root, default_scope: scope)[node]
        expect(entry.type_of(node)).to eq(entry.evaluate(node).first), write
      end
    end

    # The implicit `c[k]` read takes the tiers a plain `c[k]` call takes, so a project `[]` with no
    # signature answers from its body instead of degrading the whole write to `Dynamic[top]`.
    context "with a project-defined `[]` and no signature" do
      let(:klass) { "class C\n  def [](k) = 0\n  def []=(k, v); end\nend\nc = C.new\n" }

      it "types `c[k] += v` from the inferred `[]` body, as the plain read does" do
        expect(statement_type("#{klass}c[:a]\n", 2).describe).to eq("0")
        expect(statement_type("#{klass}c[:a] += 1\n", 2).describe).to eq("1")
      end

      it "keeps the inferred read's truthy value in `c[k] ||= v`" do
        expect(statement_type("#{klass}c[:a] ||= \"s\"\n", 2).describe).to eq('"s" | 0')
      end

      it "drops the inferred read's truthy value in `c[k] &&= v`" do
        expect(statement_type("#{klass}c[:a] &&= \"s\"\n", 2).describe).to eq('"s"')
      end

      it "reads a project singleton `[]` the same way" do
        source = "class K\n  def self.[](k) = 0\n  def self.[]=(k, v); end\nend\nK[:a] += 1\n"
        expect(statement_type(source, 1).describe).to eq("1")
      end

      it "still reads a memoizing `||=` as the rvalue when the body itself infers `Dynamic`" do
        source = "class M\n  def [](k) = @store[k]\nend\nm = M.new\nm[:k] ||= 7\n"
        expect(statement_type(source, 2).describe).to eq("7")
      end

      it "keeps the gradual arm when the body infers `Dynamic` beside `nil` (the partly-gradual rule)" do
        # The Hash control above, reached through a project body: `Dynamic[top]?` is evidence, not a lone
        # `Dynamic`, so the memo reading does not apply and the slot's untyped value stays in the answer.
        source = "class S\n  def [](k)\n    return nil unless @data\n\n    @data[k]\n  end\nend\ns = S.new\n" \
                 "s[:k] ||= 7\n"
        expect(statement_type(source, 2).describe).to eq("7 | Dynamic[top]")
      end

      it "does not bind a splat index to the body's parameters" do
        # `r[*[0, 1]]` calls `[](0, 1)`; binding the one untyped stand-in for the splat folded `keys.size` to
        # `1`, and `r[*idx] += 1 == 3` read as always falsey on a program that takes the branch.
        source = "class R\n  def [](*keys) = keys.size\nend\nr = R.new\nidx = [0, 1]\nr[*idx] += 1\n"
        expect(statement_type(source, 3).describe).to eq("Dynamic[top]")
      end

      it "agrees with the statement evaluator's answer for every operator" do
        ["c[:a] += 1", "c[:a] ||= 3", "c[:a] &&= 3"].each do |write|
          root = Prism.parse("#{klass}#{write}\n").value
          node = root.statements.body[2]
          entry = Rigor::Inference::ScopeIndexer.index(root, default_scope: scope)[node]
          expect(entry.type_of(node)).to eq(entry.evaluate(node).first), write
        end
      end
    end
  end

  # Issue #533 — a refinement (`Refined`) or subtraction (`Difference` — `non-empty-string` is
  # `String − \"\"`) erases to its base for RBS method lookup, so a method the catalog tier does not
  # promote still resolves instead of declining the whole dispatch to Dynamic.
  describe "refined-receiver RBS lookup erasure" do
    let(:project_scope) { Rigor::Scope.empty(environment: Rigor::Environment.for_project) }

    it "resolves comparison and plain methods on the predefined-constant refinements" do
      expect(project_scope.type_of(parse_expression('RUBY_VERSION != "1.0"')).describe(:short)).to eq("bool")
      expect(project_scope.type_of(parse_expression('RUBY_VERSION.split(".")')).describe(:short)).to eq("Array[String]")
    end

    it "keeps the catalog tier's refinement promotions winning (control)" do
      expect(project_scope.type_of(parse_expression("RUBY_VERSION.upcase")).describe(:short)).to eq("non-empty-string")
    end
  end

  # Issue #614 — Ruby's leading `::` names the TOP-LEVEL constant unconditionally. The rendered name is
  # un-rooted (`"Rails"`), so before the fix `::Rails` inside `module MyApp` walked `Module.nesting` like a
  # bare reference and answered the lexically nearer `MyApp::Rails` — a wrong type on correct code.
  describe "rooted constant references (#614)" do
    # Locates the single call named `selector`, typed through a full ScopeIndexer pass so the discovered
    # classes, the synthesized namespace prefixes (#528) and the singleton-method tiers are all seeded.
    def probe(source, selector)
      root = Prism.parse(source).value
      index = Rigor::Inference::ScopeIndexer.index(root, default_scope: scope)
      calls = []
      Rigor::Source::NodeWalker.each(root) { |n| calls << n if n.is_a?(Prism::CallNode) && n.name == selector }
      raise "expected exactly one `#{selector}` call, found #{calls.size}" unless calls.size == 1

      [index, calls.first]
    end

    def call_type(source, selector)
      index, call = probe(source, selector)
      index[call].type_of(call)
    end

    def receiver_class_name(source, selector)
      index, call = probe(source, selector)
      index[call.receiver].type_of(call.receiver).class_name
    end

    # The issue's own shape, with the top-level module present so the CORRECT answer is observable
    # rather than merely "not the shadow".
    def shadowed_rails
      <<~RUBY
        module Rails
          def self.logger
            :toplevel
          end
        end

        module MyApp
          module Rails
            def self.logger
              :nested
            end
          end

          def self.rooted
            ::Rails.logger
          end

          def self.lexical
            Rails.name
          end
        end
      RUBY
    end

    it "resolves `::Rails` to the top-level module, not the nested shadow" do
      expect(receiver_class_name(shadowed_rails, :logger)).to eq("Rails")
      expect(call_type(shadowed_rails, :logger).describe).to eq(":toplevel")
    end

    it "still resolves a bare `Rails` inside MyApp lexically to the shadow (control)" do
      expect(receiver_class_name(shadowed_rails, :name)).to eq("MyApp::Rails")
    end

    # #528 synthesizes a namespace singleton for every proper prefix of a compact class name, so
    # `MyApp::Rails` exists here with no `module MyApp::Rails` anywhere. It must not capture `::Rails`.
    def synthesized_prefix
      <<~RUBY
        module Rails
          def self.logger
            :toplevel
          end
        end

        class MyApp::Rails::Engine
        end

        module MyApp
          def self.rooted
            ::Rails.logger
          end

          def self.lexical
            Rails.name
          end
        end
      RUBY
    end

    it "does not let a synthesized namespace prefix capture `::Rails`" do
      expect(receiver_class_name(synthesized_prefix, :logger)).to eq("Rails")
      expect(call_type(synthesized_prefix, :logger).describe).to eq(":toplevel")
    end

    it "keeps the synthesized prefix answering the bare reference (control)" do
      expect(receiver_class_name(synthesized_prefix, :name)).to eq("MyApp::Rails")
    end

    it "resolves a rooted MULTI-SEGMENT path from the root" do
      source = <<~RUBY
        module Rails
          class Application
            def self.config
              :toplevel_config
            end
          end
        end

        module MyApp
          module Rails
            class Application
              def self.config
                :nested_config
              end
            end
          end

          def self.probe
            ::Rails::Application.config
          end
        end
      RUBY
      expect(receiver_class_name(source, :config)).to eq("Rails::Application")
      expect(call_type(source, :config).describe).to eq(":toplevel_config")
    end

    # Written out rather than substituted into `shadowed_rails`: a fixture built by `sub` goes vacuous
    # the moment the base string is reworded, and the vacuous version passes.
    it "honours the root marker inside a `class << self` body" do
      source = <<~RUBY
        module Rails
          def self.logger
            :toplevel
          end
        end

        module MyApp
          module Rails
            def self.logger
              :nested
            end
          end

          class << self
            def probe
              ::Rails.logger
            end
          end
        end
      RUBY
      expect(receiver_class_name(source, :logger)).to eq("Rails")
      expect(call_type(source, :logger).describe).to eq(":toplevel")
    end

    it "honours the root marker inside a block" do
      source = <<~RUBY
        module Rails
          def self.logger
            :toplevel
          end
        end

        module MyApp
          module Rails
            def self.logger
              :nested
            end
          end

          def self.probe
            [1].map { ::Rails.logger }
          end
        end
      RUBY
      expect(receiver_class_name(source, :logger)).to eq("Rails")
      expect(call_type(source, :logger).describe).to eq(":toplevel")
    end

    # The RBS-declared side of the same question: `::String` must reach the core class even where the
    # namespace declares its own `String`.
    def shadowed_core
      <<~RUBY
        module MyApp
          class String
            def self.build
              :nested_string
            end
          end

          def self.rooted
            ::String.new
          end

          def self.lexical
            String.build
          end
        end
      RUBY
    end

    it "resolves `::String` to the core class over a namespace's own String" do
      expect(receiver_class_name(shadowed_core, :new)).to eq("String")
      expect(call_type(shadowed_core, :new).describe(:short)).to eq("String")
    end

    it "still resolves a bare `String` inside MyApp to the namespace's own class (control)" do
      expect(receiver_class_name(shadowed_core, :build)).to eq("MyApp::String")
      expect(call_type(shadowed_core, :build).describe).to eq(":nested_string")
    end

    # A rooted reference to a name no top-level constant owns is UNRESOLVED, never the shadow: the
    # fail-soft direction is Dynamic, which fires nothing.
    it "falls back to Dynamic when only the nested shadow exists" do
      source = <<~RUBY
        module MyApp
          module Rails
            def self.logger
              :nested
            end
          end

          def self.probe
            ::Rails.logger
          end
        end
      RUBY
      expect(call_type(source, :logger).describe(:short)).to eq("Dynamic[top]")
    end

    # The unrooted-world control: with no shadow anywhere, a rooted reference behaves exactly as before.
    it "leaves a genuinely top-level-only constant unchanged (control)" do
      source = <<~RUBY
        module Rails
          def self.logger
            :toplevel
          end
        end

        module MyApp
          def self.probe
            ::Rails.logger
          end
        end
      RUBY
      expect(call_type(source, :logger).describe).to eq(":toplevel")
    end
  end

  describe "per-element Tuple / Range block folding for rfind, rindex, take_while, drop_while, partition, and count" do
    def statement_type(source, statement_index)
      root = Prism.parse(source).value
      index = Rigor::Inference::ScopeIndexer.index(root, default_scope: scope)
      node = root.statements.body[statement_index]
      index[node].type_of(node)
    end

    it "folds rfind and rindex from right to left on Tuple receivers" do
      expect(scope.type_of(parse_expression("[10, 20, 30].rfind { |x| x > 15 }")).describe).to eq("30")
      expect(scope.type_of(parse_expression("[10, 20, 30].rfind { |x| x > 99 }")).describe).to eq("nil")
      expect(scope.type_of(parse_expression("[10, 20, 30].rfind(-> { :none }) { |x| x > 99 }")).describe)
        .to eq("10 | 20 | 30 | Dynamic[top]")
      expect(scope.type_of(parse_expression("[10, 20, 10].rindex { |x| x == 10 }")).describe).to eq("2")
      expect(scope.type_of(parse_expression("[10, 20, 10].rindex { |x| x == 99 }")).describe).to eq("nil")
    end

    it "does not fold Array-only index / rindex / rfind on Range receivers" do
      expect(scope.type_of(parse_expression("(1..3).index { |x| x == 2 }")).describe).to eq("Dynamic[top]")
      expect(scope.type_of(parse_expression("(1..3).rindex { |x| x == 2 }")).describe).to eq("Dynamic[top]")
      expect(scope.type_of(parse_expression("(1..3).rfind { |x| x == 2 }")).describe).to eq("Dynamic[top]")
    end

    it "floors rfind and rindex when the block rebinds a captured local across iterations (#587b)" do
      rfind_src = "seen = 0\n[10, 20].rfind { |x| seen += 1; seen == 2 }\n"
      rindex_src = "seen = 0\n[10, 20].rindex { |x| seen += 1; seen == 2 }\n"
      expect(statement_type(rfind_src, 1).describe).to eq("10 | 20 | nil")
      expect(statement_type(rindex_src, 1).describe).to eq("Integer?")
    end

    it "marks RepeatedOrWrites from right to left on rfind / rindex" do
      # On `[1, 2].rfind`, `2` runs FIRST (unmarked memo `||=`) and `1` runs SECOND (marked), so `== 2` folds to `2`
      # while `== 1` does not falsely fold to `1`.
      expect(statement_type("cache = {}\n[1, 2].rfind { |e| (cache[:last] ||= e) == 2 }\n", 1).describe).to eq("2")
      expect(statement_type("cache = {}\n[1, 2].rfind { |e| (cache[:last] ||= e) == 1 }\n", 1).describe)
        .to eq("1 | 2 | nil")
    end

    it "folds take_while, drop_while, partition, and count per element and floors on undecided predicates" do
      expect(scope.type_of(parse_expression("[1, 2, 3, 1].take_while { |x| x < 3 }")).describe).to eq("[1, 2]")
      expect(scope.type_of(parse_expression("[1, 2, 3, 1].drop_while { |x| x < 3 }")).describe).to eq("[3, 1]")
      expect(scope.type_of(parse_expression("[1, 2, 3].take_while { |x| x == 3 ? nil : true }")).describe)
        .to eq("[1, 2]")
      expect(scope.type_of(parse_expression("[1, 2, 3].drop_while { |x| x == 2 ? nil : true }")).describe)
        .to eq("[2, 3]")
      expect(statement_type("flag = rand > 0.5\n[1, 2, 3].take_while { |e| e == 1 ? flag : false }\n", 1).describe)
        .to eq("Array[1 | 2 | 3]")
      expect(statement_type("flag = rand > 0.5\n[1, 2, 3].drop_while { |e| e == 1 ? flag : false }\n", 1).describe)
        .to eq("Array[1 | 2 | 3]")
      expect(statement_type("flag = rand > 0.5\n[1, 2, 3].rfind { |e| e == 1 || (e == 3 && flag) }\n", 1).describe)
        .to eq("1 | 3")
      expect(statement_type("flag = rand > 0.5\n[1, 2, 3].rindex { |e| e == 1 || (e == 3 && flag) }\n", 1).describe)
        .to eq("0 | 2")
      expect(scope.type_of(parse_expression("[1, 2, 3].partition { |x| x.odd? }")).describe).to eq("[[1, 3], [2]]")
      expect(scope.type_of(parse_expression("[nil, 1, false].partition { |x| x }")).describe)
        .to eq("[[1], [nil, false]]")
      expect(scope.type_of(parse_expression("[1, 2].partition { |x| x == 1 ? nil : true }")).describe)
        .to eq("[[2], [1]]")
      expect(scope.type_of(parse_expression("[1, 2].reject { |x| x == 1 ? nil : true }")).describe).to eq("[1]")
      expect(scope.type_of(parse_expression("[1, 2, 3].count { |x| x.odd? }")).describe).to eq("2")

      count_rebound = "seen = 0\n[1, 2].count { |x| seen += 1; seen == 2 }\n"
      expect(statement_type(count_rebound, 1).describe).to eq("Integer")
    end
  end
end
