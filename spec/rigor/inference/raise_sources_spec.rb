# frozen_string_literal: true

require "spec_helper"
require "prism"
require "rigor/inference/raise_sources"

# ADR-139 slice E1 (#3789): the raise sources of a `begin` body — the scopes a rescue clause can be entered from —
# and the one reader that consumes them, the #2691 fact filter at a rescue clause's entry.
RSpec.describe "Rigor::Inference::RaiseSources" do
  let(:string_nominal) { Rigor::Type::Combinator.nominal_of("String") }
  # What a fact the edge cannot place reads: `Dynamic[top]`, not the receiver's declared type.
  let(:floor) { Rigor::Type::Combinator.untyped }

  # The scope the evaluator enters the last `probe = …` write with.
  def probe_scope(source)
    seen = nil
    on_enter = ->(node, s) { seen = s if node.is_a?(Prism::LocalVariableWriteNode) && node.name == :probe }
    Rigor::Inference::StatementEvaluator.new(scope: Rigor::Scope.empty, on_enter: on_enter, widen_clauses: true)
                                        .evaluate(Prism.parse(source).value)
    seen
  end

  # A method whose `o.r` holds an `is_a?(String)` chain fact at the `begin`, and whose rescue clause reads it.
  def local_rooted(body)
    probe_scope(<<~RUBY)
      def m(o, others, q)
        return unless o.r.is_a?(String)
        begin
      #{body.gsub(/^/, '    ')}
        rescue ArgumentError
          probe = o.r
        end
      end
    RUBY
  end

  # The same with the chain rooted at `@o`.
  def ivar_rooted(body)
    probe_scope(<<~RUBY)
      def m(q)
        return unless @o.r.is_a?(String)
        begin
      #{body.gsub(/^/, '    ')}
        rescue ArgumentError
          probe = @o.r
        end
      end
    RUBY
  end

  def local_fact(body) = local_rooted(body).method_chain_narrowing(:local, :o, :r)
  def ivar_fact(body) = ivar_rooted(body).method_chain_narrowing(:ivar, :@o, :r)

  # Characterisation: each row answers the same before and after E1. The FP rows are false-positive guards — the
  # fact must stay kept, since dropping it for a body that never touches the receiver is a possible report on a
  # correct program.
  describe "characterisation at a rescue clause's entry" do
    it "A: floors the fact a statement-level attribute write invalidated" do
      expect(local_fact("o.r = 2\nInteger('x')")).to eq(floor)
    end

    it "G1 (FP guard): keeps the fact past a block that does not touch the receiver" do
      expect(local_fact("[1].each { |i| Integer('x') }")).to eq(string_nominal)
    end

    it "G2 (FP guard): keeps the fact past an unknown receiver's block that does not touch it" do
      expect(local_fact("q.walk { |i| Integer('x') }")).to eq(string_nominal)
    end

    it "G3 (FP guard): keeps the fact when a block parameter shadows the receiver's name" do
      expect(local_fact("others.each { |o| o.r = 2; Integer('x') }")).to eq(string_nominal)
    end

    it "G4 (FP guard): keeps the fact when a block writes another object's attribute" do
      expect(local_fact("[Box.new(1)].each { |b| b.r = 2; Integer('x') }")).to eq(string_nominal)
    end

    it "G5 (FP guard): keeps the fact past a nested `def` that writes the attribute" do
      expect(local_fact("def inner(o) = o.r = 2\nInteger('x')")).to eq(string_nominal)
    end

    it "G6 (FP guard): keeps the fact past a `->` literal that writes the attribute" do
      expect(local_fact("f = -> { o.r = 2 }\nInteger('x')")).to eq(string_nominal)
    end

    it "G7 (FP guard): keeps the fact past a stored block that writes the attribute" do
      expect(local_fact("f = lambda { o.r = 2 }\nInteger('x')")).to eq(string_nominal)
      expect(local_fact("Thread.new { o.r = 2 }\nInteger('x')")).to eq(string_nominal)
    end

    it "G8 (FP guard): keeps an `@o` fact past a `Class.new` body, which runs on another `self`" do
      expect(ivar_fact("k = Class.new do\n  def go = @o = nil\nend\nInteger('x')")).to eq(string_nominal)
    end

    it "G9 (FP guard): keeps an `@o` fact past an `instance_eval` block" do
      expect(ivar_fact("q.instance_eval { Integer('x') }")).to eq(string_nominal)
    end

    # The engine marks a block whose `self` may be another object opaque (`Scope#entering_opaque_block`); a write to
    # `@o` there may be the other object's, so the source abstains on the outer `@o` fact.
    ['Holder.new.instance_exec { @o.r = nil; Integer("x") }', 'Holder.new.instance_eval { @o.r = nil; Integer("x") }',
     'q.instance_exec { @o.r = nil; Integer("x") }'].each do |body|
      it "G9b (FP guard): keeps an `@o` fact past a write inside a block that may run on another `self` (#{body})" do
        expect(ivar_fact(body)).to eq(string_nominal)
      end
    end

    it "G10 (FP guard): keeps the fact past a re-narrowing in a condition" do
      expect(local_fact("x = o.r.is_a?(String) && o.r.empty? ? 1 : 2\nInteger('x')")).to eq(string_nominal)
    end

    it "G11 (FP guard): keeps the fact past blocks that only read the attribute" do
      expect(local_fact("[1].each { |i| puts(o.r.size) }\n[1, 2].map { |i| o.r + i.to_s }")).to eq(string_nominal)
    end

    # Master's own precision loss: the `&&` right operand re-narrows the fact to a new object, so the identity test
    # fails. E1 changes it in neither direction.
    it "P1: floors the fact past a re-narrowing in a modifier `if`'s `&&` operand" do
      expect(local_fact("puts(1) if o.r && o.r.size > 3\nInteger('x')")).to eq(floor)
    end
  end

  # The behaviour E1 changes: a write inside a call's block, before a raise there, now ends the fact. Each row
  # kept the fact before E1 (#2923). The fact floors to `Dynamic[top]` rather than going absent: an absent fact hands
  # the read to the receiver's declared type, which can report a `nil` no one stored.
  describe "a block body's raise at a rescue clause's entry" do
    it "B1: floors the fact a block wrote before raising (the edge matrix's rescue_in_block/chain)" do
      expect(local_fact("[1].each do\n  o.r = 2\n  raise ArgumentError\nend")).to eq(floor)
    end

    it "B2: floors the fact a nested block wrote before raising" do
      expect(local_fact("[1].each { [2].each { o.r = 2; raise ArgumentError } }")).to eq(floor)
    end

    it "B3: floors the fact a block inside a loop wrote" do
      expect(local_fact("i = 0\nwhile i < 2\n  [1].each { o.r = 2 }\n  i += 1\nend\nInteger('x')")).to eq(floor)
    end

    it "B4: floors the fact a block wrote before raising, under a retry edge" do
      scope = probe_scope(<<~RUBY)
        def m(o, n)
          return unless o.r.is_a?(String)
          begin
            n += 1
            [1].each { o.r = 2; raise ArgumentError if n < 2 }
          rescue ArgumentError
            probe = o.r
            retry
          end
        end
      RUBY
      expect(scope.method_chain_narrowing(:local, :o, :r)).to eq(floor)
    end

    it "B5: floors the fact an unknown receiver's block wrote before raising" do
      expect(local_fact("q.walk { o.r = 2; raise ArgumentError }")).to eq(floor)
    end
  end

  # Review round 1 of #3806: a block source drops a chain or indexed fact only when the block writes that fact's
  # chain. A block that only reads or re-narrows `o.r` loses the fact inside its own body (any call on the root
  # invalidates it, #3807), and dropping it at the rescue entry reported on correct programs. The guards run under
  # `[1].each`, whose block keeps `self`, so the `@o` rows exercise this gate and not the opaque-`self` abstention.
  describe "the write gate on a block source" do
    ["[1].each { |y| Integer(y) if R }", "[1].each { |y| x = R; Integer(x) }",
     "[1].each { |y| puts(R ? 1 : 2); Integer(y) }"].each do |shape|
      it "W1 (FP guard): keeps the fact past a block that only reads it (#{shape.sub('R', 'o.r')})" do
        expect(local_fact(shape.gsub("R", "o.r"))).to eq(string_nominal)
      end

      it "W1 (FP guard): keeps the `@o` fact past a block that only reads it (#{shape.sub('R', '@o.r')})" do
        expect(ivar_fact(shape.gsub("R", "@o.r"))).to eq(string_nominal)
      end
    end

    it "W2: floors the fact a block's attribute write invalidated" do
      expect(local_fact("[1].each { |y| o.r = nil; Integer(y) }")).to eq(floor)
      expect(ivar_fact("[1].each { |y| @o.r = nil; Integer(y) }")).to eq(floor)
    end

    it "W3: floors the fact when a block reassigns the root" do
      expect(local_fact("[1].each { |y| o = q; Integer(y) }")).to eq(floor)
    end

    it "W3: drops the `@o` fact when a block reassigns `@o`" do
      expect(ivar_fact("[1].each { |y| @o = q; Integer(y) }")).to be_nil
    end

    # The entry scope installs the indexed fact, as `method_chain_narrowing_spec.rb`'s rescue-entry rows do.
    def indexed_fact(body, type = string_nominal)
      base = Rigor::Scope.empty.with_ivar(:@h, Rigor::Type::Combinator.untyped)
                         .with_indexed_narrowing(:ivar, :@h, :k, type)
      seen = nil
      on_enter = ->(node, s) { seen = s if node.is_a?(Prism::LocalVariableWriteNode) && node.name == :probe }
      source = "begin\n#{body}\nrescue ArgumentError\n  probe = @h[:k]\nend\n"
      Rigor::Inference::StatementEvaluator.new(scope: base, on_enter: on_enter, widen_clauses: true)
                                          .evaluate(Prism.parse(source).value)
      seen.indexed_narrowing(:ivar, :@h, :k)
    end

    it "W4 (FP guard): keeps an indexed fact past a block that only reads the slot" do
      expect(indexed_fact("[1].each { |y| puts(@h[:k]); Integer(y) }")).to eq(string_nominal)
    end

    it "W4: floors an indexed fact a block's index write invalidated" do
      expect(indexed_fact("[1].each { |y| @h[:k] = nil; Integer(y) }")).to eq(floor)
    end

    # Review round 2 of #3806: `||=` writes only when the slot reads `nil` or `false`, so on a fact whose type holds
    # neither it cannot fire, and the block source abstains.
    ["[1].each { |y| o.r ||= 'z'; Integer(y) }", "[1].each { |y| o&.r ||= 'z'; Integer(y) }"].each do |body|
      it "W5 (FP guard): keeps a truthy chain fact past a block's or-write (#{body})" do
        expect(local_fact(body)).to eq(string_nominal)
      end
    end

    # The entry scope installs a `String | nil` fact; `scopes:` makes `o` parse as the local the scope binds.
    it "W5: floors a chain fact that admits `nil` past a block's or-write" do
      maybe = Rigor::Type::Combinator.union(string_nominal, Rigor::Type::Combinator.constant_of(nil))
      base = Rigor::Scope.empty.with_local(:o, Rigor::Type::Combinator.untyped)
                         .with_method_chain_narrowing(:local, :o, :r, maybe)
      seen = nil
      on_enter = ->(node, s) { seen = s if node.is_a?(Prism::LocalVariableWriteNode) && node.name == :probe }
      source = "begin\n[1].each { |y| o.r ||= 'z'; Integer(y) }\nrescue ArgumentError\n  probe = o.r\nend\n"
      Rigor::Inference::StatementEvaluator.new(scope: base, on_enter: on_enter, widen_clauses: true)
                                          .evaluate(Prism.parse(source, scopes: [[:o]]).value)
      expect(seen.method_chain_narrowing(:local, :o, :r)).to eq(floor)
    end

    it "W6 (FP guard): keeps a truthy indexed fact past a block's index or-write" do
      expect(indexed_fact("[1].each { |y| @h[:k] ||= 'v'; Integer(y) }")).to eq(string_nominal)
    end

    it "W6: floors an indexed fact that admits `nil` past a block's index or-write" do
      maybe = Rigor::Type::Combinator.union(string_nominal, Rigor::Type::Combinator.constant_of(nil))
      expect(indexed_fact("[1].each { |y| @h[:k] ||= 'v'; Integer(y) }", maybe)).to eq(floor)
    end
  end

  # The sources one evaluation of a `begin` (the program's last statement) records. Assertions read the distinct
  # bindings of a name over the sources, never an exact list or a count: the evaluator may record a source twice.
  describe "the recorder" do
    def sources_of(source)
      *prefix, begin_node = Prism.parse(source).value.statements.body
      entry = prefix.reduce(Rigor::Scope.empty) { |scope, stmt| scope.evaluate(stmt).last }
      collector = Rigor::Inference::RaiseSources.collector(begin_node.statements, entry)
      Rigor::Inference::StatementEvaluator.with_raise_collector(collector) { entry.evaluate(begin_node.statements) }
      collector.scopes.zip(collector.views)
    end

    def bindings(source, name, kind: :local)
      sources_of(source).map { |scope, _| scope.public_send(kind, name)&.describe }.uniq
    end

    def program(body, prelude: "x = nil")
      "#{prelude}\nbegin\n#{body}\nrescue ArgumentError\nend"
    end

    it "R1: records the scope an operand is entered with after an earlier operand wrote" do
      expect(bindings(program('work(x = "s", Integer(s))'), :x)).to include("nil", '"s"')
    end

    it "R2: records an operand's write the same call then resets" do
      expect(bindings(program('work(x = "s", Integer(s), x = nil)'), :x)).to include('"s"')
    end

    it "R3: records an `&&` operand's write a later operand resets" do
      expect(bindings(program('(x = "s") && Integer(s) && (x = nil)'), :x)).to include('"s"')
    end

    # Without parentheses no statement list holds the write, so only the entry of the `and`'s right operand
    # ({StatementEvaluator#evaluate}) sees it.
    it "R3b: records the entry of an `and` operand after an earlier one wrote" do
      expect(bindings(program('x = "s" and Integer(s) and x = nil'), :x)).to include('"s"')
    end

    # The pure operand `s` is entered after `x = "s"` moved the scope ({StatementEvaluator#thread_operand}); the
    # nested call's entry records the same scope, so removing either recording alone leaves this passing.
    it "R11: records a pure operand entered after an earlier operand wrote" do
      expect(bindings(program('work(x = "s", s, reset(x = nil))'), :x)).to include('"s"')
    end

    # The call raises after its operand wrote and before the statement's own write lands
    # ({StatementEvaluator#invoke_from}).
    it "R12: records a call's scope after its operands wrote" do
      expect(bindings(program('x = work(x = "s")'), :x)).to include('"s"')
    end

    # The second binding is the statement's post-scope, ADR-139 WD3's interim source: the write lands only after
    # `work(s)` returned, so no raise from it sees it.
    it "R4: records the entry and the statement's post-scope of a write from a call" do
      expect(bindings("r = nil\nbegin\n  r = work(s)\nrescue\nend", :r)).to include("nil", "Dynamic[top]")
    end

    it "R5: records a write on a branch that then raises" do
      expect(bindings(program("if c\n  x = 1\n  raise ArgumentError\nend"), :x)).to include("1")
    end

    it "R6: records a block body's write under a view that does not hide the outer local" do
      sources = sources_of(program("[1].each do\n  x = 2\n  raise ArgumentError\nend"))
      in_block = sources.select { |scope, view| view && scope.local(:x)&.describe == "2" }
      expect(in_block).not_to be_empty
      expect(in_block.map(&:last)).to all(satisfy { |view| !view.locals.include?(:x) })
    end

    ["[1].each { |x| x = 2; work }", "[1].each { |i; x| x = 2; work }"].each do |body|
      it "R7: hides a block-declared local from its body's sources (#{body})" do
        rebound = sources_of(program(body, prelude: 'x = "a"')).reject { |scope, _| scope.local(:x)&.describe == '"a"' }
        expect(rebound).not_to be_empty
        expect(rebound.map(&:last)).to all(satisfy { |view| view&.locals&.include?(:x) })
      end
    end

    ["def inner\n  x = 2\n  work\nend\nwork", "f = -> { x = 2; work }\nwork"].each do |body|
      it "R8: records nothing from a body that runs later (#{body.lines.first.strip})" do
        expect(bindings(program(body), :x)).not_to include("2")
      end
    end

    it "R9: records each loop pass" do
      expect(bindings(program("while i < 3\n  i += 1\n  work\nend", prelude: "i = 0"), :i).size).to be > 2
    end

    it "R10: records a block body's instance-variable and global writes" do
      expect(bindings(program("[1].each { @x = 2; work }", prelude: '@x = "a"'), :@x, kind: :ivar)).to include("2")
      expect(bindings(program("[1].each { $g = 2; work }", prelude: '$g = "a"'), :$g, kind: :global)).to include("2")
    end
  end

  describe ".frame" do
    let(:raise_sources) { Rigor::Inference::RaiseSources }

    # One snippet per barrier class, looked up from BARRIER_CLASSES, so a new `[:frame]` or `[:deferred]` row
    # without a snippet fails here.
    let(:barrier_snippets) do
      {
        Prism::DefNode => "def m\n  y\nend", Prism::ClassNode => "class K\n  y\nend",
        Prism::ModuleNode => "module M\n  y\nend", Prism::SingletonClassNode => "class << self\n  y\nend",
        Prism::LambdaNode => "-> { y }", Prism::PreExecutionNode => "BEGIN { y }",
        Prism::PostExecutionNode => "END { y }"
      }
    end

    def nodes_of(node, found = [])
      found << node
      node.rigor_each_child { |child| nodes_of(child, found) }
      found
    end

    # The first call to `name` under `root`.
    def call_named(root, name)
      nodes_of(root).find { |node| node.is_a?(Prism::CallNode) && node.name == name }
    end

    def body_of(source) = Prism.parse(source).value.statements

    it "F1: maps a statement of the body's own frame to a nil view" do
      body = body_of("work\n[1].each { |i| y }")
      expect(raise_sources.frame(body)).to include(call_named(body, :work) => nil)
    end

    it "F2: maps a statement of a block to the block's parameters and the locals it first assigns" do
      body = body_of("[1].each { |i| z = 1; y }")
      expect(raise_sources.frame(body).fetch(call_named(body, :y)).locals).to contain_exactly(:i, :z)
    end

    it "F3: gives a nested block's statements both blocks' names" do
      body = body_of("[1].each { |i| [2].each { |j| y } }")
      expect(raise_sources.frame(body).fetch(call_named(body, :y)).locals).to contain_exactly(:i, :j)
    end

    Rigor::Inference::RaiseSources::BARRIER_CLASSES.each do |klass|
      it "F4: leaves out every node under a #{klass.name.split('::').last} but its header" do
        if klass == Prism::ProgramNode
          expect(raise_sources.frame(Prism.parse("y").value)).to be_empty
        else
          body = body_of("work\n#{barrier_snippets.fetch(klass)}")
          barrier = body.body.last
          expect(barrier).to be_a(klass)
          map = raise_sources.frame(body)
          expect(map).to include(call_named(body, :work) => nil)
          header = raise_sources.header(barrier)
          expect(nodes_of(barrier).select { |node| map.key?(node) }).to eq(header ? nodes_of(header) : [])
        end
      end
    end

    { "class K < (h); y; end" => "a class's superclass", "class << h; y; end" => "a `class <<`'s object",
      "def h.m(a = y) = y" => "a `def`'s receiver" }.each do |source, label|
      it "F4: holds #{label}, which runs where it is written" do
        body = body_of(source)
        map = raise_sources.frame(body)
        expect(map).to include(call_named(body, :h) => nil)
        expect(map.keys.grep(Prism::CallNode).map(&:name)).to eq([:h])
      end
    end

    %w[lambda proc define_method(:m) Thread.new].each do |call|
      it "F5: keeps the call `#{call} { }` and leaves out its block" do
        body = body_of("#{call} { y }")
        map = raise_sources.frame(body)
        expect(map).to include(body.body.first => nil)
        expect(map.key?(body.body.first.block)).to be(false)
        expect(map.key?(call_named(body, :y))).to be(false)
      end
    end

    it "F6: is frozen" do
      expect(raise_sources.frame(body_of("work"))).to be_frozen
    end
  end
end
