# frozen_string_literal: true

require "spec_helper"

# Issue #2608 — a collection remover or filter narrows its receiver's element (Hash key / value) type by what Ruby
# guarantees it removed. Every narrowing example has a control in the same position: a remover that cannot say what
# it removed (`sort!`, `pop`, a non-literal `delete`, an unknown predicate), which must keep today's reading.
RSpec.describe "collection remover narrowing", type: :runner do
  def diagnostics(source, sig: {})
    analyze(%(require "rigor/testing"\ninclude Rigor::Testing\n#{source}), sig: sig).diagnostics
  end

  def dumped_types(source, sig: {})
    diagnostics(source, sig: sig).filter_map do |diagnostic|
      diagnostic.message.delete_prefix("dump_type: ") if diagnostic.message.start_with?("dump_type")
    end
  end

  # Elements that are `1` / `"s"` or `nil` at runtime, which a literal alone cannot spell.
  def maybe_one = "def mk = gets ? 1 : nil\ndef ms = gets ? \"s\" : nil\n"

  def rules(source, prefix = "call.", sig: {})
    diagnostics(source, sig: sig).filter_map do |diagnostic|
      diagnostic.rule if diagnostic.rule.to_s.start_with?(prefix)
    end
  end

  describe "the issue's gradual Hash" do
    # `h.inspect` is a call no #2555 reader list admits, so the Hash carries no construction fact (whose remover floor
    # would drop the nil on its own): this is the gradual carrier the issue reports on. A receiver is no holder.
    def issue_source(remover)
      <<~RUBY
        def key = gets.to_s
        h = {}
        h[key] = 1
        h[key] = nil
        #{remover}
        h.each_value { |v| v + 1 }
        h.inspect
      RUBY
    end

    it "drops the stored nil under `compact!`" do
      expect(rules(issue_source("h.compact!"))).to be_empty
    end

    it "keeps it with no remover (control)" do
      expect(rules(issue_source("nil"))).to eq(["call.possible-nil-receiver"])
    end
  end

  describe "Array#compact!" do
    it "reads a literal's surviving element without nil, and `first` keeps its optimistic reading" do
      expect(dumped_types("a = [1, nil]\na.compact!\ndump_type(a.dup)\ndump_type(a.first)\n"))
        .to eq(%w[Array[Integer] 1])
      expect(rules("a = [1, nil]\na.compact!\na.first + 1\n")).to be_empty
    end

    it "keeps the nil under a value-preserving mutator (control)" do
      expect(dumped_types("a = [1, nil]\na.sort!\ndump_type(a.dup)\n")).to eq(["Array[Integer?]"])
    end

    it "narrows inside a branch, and the join reads the union of the arms" do
      expect(dumped_types("#{maybe_one}a = [mk, 2]\na.compact! if gets\ndump_type(a.dup)\n"))
        .to eq(["Array[Integer?] | Array[Integer]"])
    end

    # Guard: the loop's join already reads the stored arm back.
    it "keeps the arm a loop stores again after the remover (guard)" do
      expect(dumped_types("#{maybe_one}a = [mk, 2]\nwhile gets\n  a.compact!\n  a << nil\nend\ndump_type(a.dup)\n"))
        .to eq(["Array[Integer?]"])
    end

    # Guard (review round 2 of #2621): a narrowing is a fact about the object, and any method or any other object
    # that holds an instance variable can write it, so an ivar receiver never narrows.
    it "does not narrow an instance variable (guard)" do
      expect(dumped_types("#{maybe_one}@a = [mk, 2]\n@a.compact!\ndump_type(@a.dup)\n")).to eq(["Array[Integer?]"])
    end

    # Review round 1 of #2621 — a write through another holder after the call would outlive the narrowing, so a
    # receiver the body may write that way keeps the ordinary reading. Each pairs with a control that narrows.
    describe "a receiver another holder may write" do
      # The reading right after the filter, through `.dup`: an argument is a holder too, so `dump_type(l)` itself would
      # skip the narrowing. A narrowed reading is `Array[Integer]` (`is_a?` narrows a gradual element to `Integer`
      # too); the ordinary one keeps the `nil` or the gradual arm the binding carried.
      def narrowed(prefix, suffix = "")
        filter = "l.select! { |x| x.is_a?(Integer) }"
        dumped_types("#{maybe_one}l = [mk, 2]\n#{prefix}\n#{filter}\ndump_type(l.dup)\n#{suffix}\n").first
      end

      it "narrows with no other holder (control)" do
        expect(narrowed("nil")).to eq("Array[Integer]")
      end

      {
        "a copy into another local" => ["al = l", ""],
        "a copy made from the receiver's alias" => ["al = l\nl = al", ""],
        "a multiple assignment" => ["al, x = l, 1", ""],
        "a conditional copy" => ["al = gets ? l : []", ""],
        "a `||` copy" => ["al = l || []", ""],
        "a begin-block copy" => ["al = begin\n  l\nend", ""],
        "a parenthesised sequence copy" => ["al = (nil; l)", ""],
        "a self-returning call's value" => ["al = l.push(1)", ""],
        "a self-returning iterator's value" => ["al = l.each { nil }", ""],
        "an index write's value" => ["box = {}", "box[:k] = l.to_a"],
        "an index write's value read through a reader" => ["box = {}", "box[:k] = l.first"],
        "an attribute write's value" => ["S = Struct.new(:v)\nst = S.new(1)", "st.v = (l if gets)"],
        "an operator write's value" => ["acc = []", "acc += [l]"],
        "a case/in subject" => ["", "case l\nin al then al << nil\nend"],
        "a rightward pattern" => ["", "l => al"],
        "an argument a self-returning call hands on" => ["def keep(x) = x", "keep(l.push(1))"],
        "an argument `to_a` hands on" => ["def keep(x) = x", "keep(l.to_a)"],
        "a pure reader's argument" => ["l3 = [1]", "puts l3.fetch(5, l)"],
        "a parenthesised reflective receiver" => ["", "(l).send(:<<, nil)"],
        "an instance-variable copy" => ["@k = l", ""],
        "a proc created earlier" => ["pr = proc { l << nil }", "pr.call"],
        "a lambda created later" => ["", "pr = -> { l << nil }\npr.call"],
        "a block a non-iterator keeps" => ["define_singleton_method(:f) { l << nil }", ""],
        "send" => ["", "l.send(:<<, nil)"],
        "instance_eval" => ["", "l.instance_eval { push(nil) }"],
        "tap" => ["", "l.tap { |t| t << nil }"],
        "binding" => ["", "binding"],
        "another closure's binding" => ["", "-> {}.binding.local_variable_get(:l) << nil"],
        "a Hash value" => ["hh = { k: l }", "hh[:k] << 1"],
        "an Array element" => ["", "[l].each { |b| b << 1 }"],
        "an Array element assigned to a local" => ["box = [l]", "box[0] << 1"],
        "a splat" => ["", "puts [*l].size"],
        "a constructor argument that keeps it" =>
          ["class Keep\n  def initialize(a) = @a = a\n  def add = @a << 1\nend\nkp = Keep.new(l)", "kp.add"],
        "a keyword argument" => ["def keep(into:) = into", "keep(into: l)"],
        "a block-pass argument" => ["", "[1].each(&l)"],
        "a keyword splat" => ["def ks(**o) = o", "ks(**l)"]
      }.each do |holder, (prefix, suffix)|
        it "keeps the ordinary reading under #{holder}" do
          expect(narrowed(prefix, suffix)).not_to eq("Array[Integer]")
        end
      end

      it "still narrows a local used only as a receiver, a return value and the last expression (control)" do
        source = "#{maybe_one}def f\n  l = [mk, 2]\n  puts l.size\n  l.select! { |x| x.is_a?(Integer) }\n  " \
                 "dump_type(l.dup)\n  return l if gets\n  l\nend\n"
        expect(dumped_types(source)).to eq(["Array[Integer]"])
      end

      it "still narrows a local only an iterator block reads (control)" do
        expect(narrowed("[1].each { l.size }")).to eq("Array[Integer]")
      end

      it "keeps the ordinary reading of a multiple assignment's target" do
        source = "#{maybe_one}l2 = [mk, 2]\nl, z = l2, 1\nl.select! { |x| x.is_a?(Integer) }\ndump_type(l.dup)\n"
        expect(dumped_types(source)).to eq(["Array[Integer?]"])
      end

      it "keeps the ordinary reading of a pattern's binding" do
        source = "#{maybe_one}l2 = [mk, 2]\ncase l2\nin l then l.select! { |x| x.is_a?(Integer) }\nend\n" \
                 "dump_type(l.dup)\n"
        expect(dumped_types(source).first).to eq("Array[Integer?]")
      end

      # Issue #2335 — the copied-from name takes the unknown store of a mutation through its copy, not its literal.
      it "keeps the ordinary reading of both names of an alias" do
        expect(dumped_types("#{maybe_one}a = [mk, 2]\nb = a\nb.compact!\ndump_type(a.dup)\ndump_type(b.dup)\n"))
          .to eq(["Array[Dynamic[top] | Integer | nil]", "Array[Integer?]"])
      end
    end

    it "narrows no candidate of a receiver that selects among bindings" do
      expect(dumped_types("#{maybe_one}a = [mk, 2]\n(gets ? a : [3]).compact!\ndump_type(a.dup)\n"))
        .to eq(["Array[Integer?]"])
    end

    it "narrows a declared parameter's binding in its body, and not the caller's argument" do
      source = <<~RUBY
        class C
          def f(xs)
            xs.compact!
            dump_type(xs.dup)
            xs.first + 1
          end

          def g(ys)
            f(ys)
            dump_type(ys.dup)
          end
        end
      RUBY
      sig = { "c.rbs" => "class C\n  def f: (Array[Integer?]) -> Integer\n  def g: (Array[Integer?]) -> void\nend\n" }
      callee, caller = dumped_types(source, sig: sig)
      expect(callee).to eq("Array[Integer]")
      # Since #2595 the callee's `compact!` is a counted write, so the callee floor reads `ys` bare (`Array`) rather
      # than keeping `Array[Integer?]` (a remover-only floor is #2634). Either way the caller is not narrowed.
      expect(caller).not_to eq("Array[Integer]")
      expect(rules(source, sig: sig)).to be_empty
    end
  end

  # Guard: a call that narrows nothing answers the scope it was given, so a rebind does not drop the binding's
  # origins and facts the way a write would.
  # Inside a method body: `yield l` and `super(l)` hand the local on as any argument does.
  {
    "a yield argument" => "def f\n  l = [mk, 2]\n  yield l\n  l.select! { |x| x.is_a?(Integer) }\n  " \
                          "dump_type(l.dup)\nend\n",
    "a super argument" => "class P\n  def f(x) = x\nend\nclass Q < P\n  def f(_y)\n    l = [mk, 2]\n    " \
                          "super(l)\n    l.select! { |x| x.is_a?(Integer) }\n    dump_type(l.dup)\n  end\nend\n"
  }.each do |holder, body|
    it "keeps the ordinary reading under #{holder}" do
      # Issue #3340 — the block a `yield` runs may store into the literal it is handed, so its ordinary reading
      # carries one unknown store. A `super` hands it to a method the census does not follow, so the tuple takes the
      # argument hand-off floor (ADR-135 S3), gradual at the top, every element with it (#4016). Either way the remover
      # does not narrow: the yield keeps the `nil`, and the floored copy keeps the gradual top over the bare nominal.
      ordinary = holder == "a yield argument" ? "Array[Dynamic[top]?]" : "Dynamic[Array]"
      expect(dumped_types("#{maybe_one}#{body}")).to eq([ordinary])
    end
  end

  it "keeps the ordinary reading of a parameter a zero-argument super passes on" do
    source = "#{maybe_one}class P\n  def f(x) = x\nend\nclass Q < P\n  def f(l)\n    super\n    " \
             "l.select! { |x| x.is_a?(Integer) }\n    dump_type(l.dup)\n  end\nend\n"
    method_sig = "def f: (Array[Integer?]) -> untyped"
    sig = { "q.rbs" => "class P\n  #{method_sig}\nend\nclass Q < P\n  #{method_sig}\nend\n" }
    expect(dumped_types(source, sig: sig)).to eq(["Array[Integer?]"])
  end

  it "keeps the ordinary reading of a copy a project `self.[]` returns" do
    source = "#{maybe_one}class Box\n  def self.[](x) = x\nend\nl = [mk, 2]\na = Box[l]\n" \
             "a.select! { |x| x.is_a?(Integer) }\ndump_type(a.dup)\n"
    expect(dumped_types(source)).not_to eq(["Array[Integer]"])
  end

  it "still narrows inside a method body with no holder (control)" do
    source = "#{maybe_one}def f\n  l = [mk, 2]\n  l.select! { |x| x.is_a?(Integer) }\n  dump_type(l.dup)\nend\n"
    expect(dumped_types(source)).to eq(["Array[Integer]"])
  end

  it "narrows nothing in a scope with no known body (guard)" do
    program = Prism.parse("a = []\na.compact!").value
    call = program.statements.body.last
    maybe = Rigor::Type::Combinator.union(Rigor::Type::Combinator.nominal_of("Integer"),
                                          Rigor::Type::Combinator.constant_of(nil))
    optional = Rigor::Type::Combinator.nominal_of("Array", type_args: [maybe])
    framed = Rigor::Scope.empty.with_match_frame(program.statements).with_local(:a, optional)
    expect(Rigor::Inference::MutationWidening.narrow_remover_receiver(call, framed, [])).not_to be_nil
    bare = Rigor::Scope.empty.with_local(:a, optional)
    expect(Rigor::Inference::MutationWidening.narrow_remover_receiver(call, bare, [])).to be_nil
  end

  it "answers the same scope when the narrowing changes nothing (guard)" do
    program = Prism.parse("a = []\na.compact!").value
    call = program.statements.body.last
    integers = Rigor::Type::Combinator.nominal_of("Array", type_args: [Rigor::Type::Combinator.nominal_of("Integer")])
    scope = Rigor::Scope.empty.with_match_frame(program.statements).with_local(:a, integers)
    expect(Rigor::Inference::MutationWidening.narrow_remover_receiver(call, scope, [])).to equal(scope)
  end

  describe "a nil-test block" do
    {
      "reject!(&:nil?)" => ["a.reject!(&:nil?)", "Array[Integer]"],
      "select!(&:nil?)" => ["a.select!(&:nil?)", "Array[nil]"],
      "reject! { |x| x.nil? }" => ["a.reject! { |x| x.nil? }", "Array[Integer]"],
      "reject! { _1.nil? }" => ["a.reject! { _1.nil? }", "Array[Integer]"],
      "reject! { it.nil? }" => ["a.reject! { it.nil? }", "Array[Integer]"],
      "select! { |x| !x.nil? }" => ["a.select! { |x| !x.nil? }", "Array[Integer]"],
      "filter! { |x| x }" => ["a.filter! { |x| x }", "Array[Integer]"],
      "delete_if { |x| !x }" => ["a.delete_if { |x| !x }", "Array[Integer]"],
      "keep_if { |x| x.is_a?(Integer) }" => ["a.keep_if { |x| x.is_a?(Integer) }", "Array[Integer]"],
      "select! { |x| Integer === x }" => ["a.select! { |x| Integer === x }", "Array[Integer]"],
      "select! { |x| x.instance_of?(Integer) }" => ["a.select! { |x| x.instance_of?(Integer) }", "Array[Integer]"]
    }.each do |form, (call, expected)|
      it "narrows like the matching guard under #{form}" do
        expect(dumped_types("#{maybe_one}a = [mk, 2]\n#{call}\ndump_type(a.dup)\n")).to eq([expected])
      end
    end

    {
      "an unknown predicate" => "a.reject! { |x| foo(x) }",
      "a side effect before the predicate" => "a.reject! { |x| puts x; x.nil? }",
      "a predicate on another variable" => "y = mk\na.reject! { |_x| y.nil? }",
      "a second numbered parameter" => "a.reject! { _2.nil? }",
      "a safe-navigated test" => "a.reject! { |x| x&.nil? }",
      "a rebound parameter" => "a.reject! { |x| (x = 1).nil? }"
    }.each do |form, call|
      it "does not narrow under #{form} (guard)" do
        source = "#{maybe_one}def foo(_x) = gets ? true : false\na = [mk, 2]\n#{call}\ndump_type(a.dup)\n"
        expect(dumped_types(source)).to eq(["Array[Integer?]"])
      end
    end

    # Guard: a filter that keeps nothing says the carrier is empty, which is left to today's reading rather than
    # spelled `Array[bot]`.
    it "keeps today's reading when the kept edge is empty (guard)" do
      expect(dumped_types("a = [1, 2]\na.select! { |x| x.nil? }\ndump_type(a.dup)\n")).to eq(["Array[Integer]"])
    end

    # Guard: a block with a rest or optional parameter splats an Array element, so its first parameter is not the
    # element.
    {
      "a rest parameter" => "a.reject! { |x, *r| x.nil? }",
      "an optional parameter" => "a.reject! { |x, y = 1| x.nil? }"
    }.each do |form, call|
      it "does not narrow a block with #{form} (guard)" do
        expect(dumped_types("#{maybe_one}a = [mk, 2]\n#{call}\ndump_type(a.dup)\n")).to eq(["Array[Integer?]"])
      end
    end

    it "narrows past a block-local variable, which cannot rebind the parameter" do
      expect(dumped_types("#{maybe_one}a = [mk, 2]\na.reject! { |x; y| x.nil? }\ndump_type(a.dup)\n"))
        .to eq(["Array[Integer]"])
    end

    it "narrows a Hash value under the `|k, v|` form" do
      expect(dumped_types("#{maybe_one}h = { a: mk, b: 2 }\nh.reject! { |_k, v| v.nil? }\ndump_type(h.dup)\n"))
        .to eq(["Hash[Symbol, Integer]"])
      expect(dumped_types("#{maybe_one}h = { a: mk, b: 2 }\nh.select! { |_k, v| v }\ndump_type(h.dup)\n"))
        .to eq(["Hash[Symbol, Integer]"])
    end

    it "does not narrow a Hash under a one-parameter block, which receives the pair (control)" do
      expect(dumped_types("#{maybe_one}h = { a: mk, b: 2 }\nh.reject! { |pair| pair.nil? }\ndump_type(h.dup)\n"))
        .to eq(["Hash[Symbol, Integer?]"])
    end

    it "narrows a Set element" do
      expect(dumped_types("#{maybe_one}s = Set[ms, \"t\"]\ns.reject! { |x| x.nil? }\ndump_type(s.dup)\n"))
        .to eq(["Set[Dynamic[top] | String]"])
    end
  end

  describe "a literal-nil delete" do
    it "drops nil from an Array element, and a non-literal argument keeps it (control)" do
      expect(dumped_types("#{maybe_one}a = [mk, 2]\na.delete(nil)\ndump_type(a.dup)\n")).to eq(["Array[Integer]"])
      expect(dumped_types("#{maybe_one}a = [mk, 2]\na.delete(mk)\ndump_type(a.dup)\n")).to eq(["Array[Integer?]"])
    end

    it "drops nil from a Set element under `delete` and `delete?`" do
      expect(dumped_types("#{maybe_one}s = Set[ms, \"t\"]\ns.delete(nil)\ndump_type(s.dup)\n"))
        .to eq(["Set[Dynamic[top] | String]"])
      expect(dumped_types("#{maybe_one}s = Set[ms, \"t\"]\ns.delete?(nil)\ndump_type(s.dup)\n"))
        .to eq(["Set[Dynamic[top] | String]"])
    end

    it "drops nil from a Hash key, and leaves the value alone" do
      source = "#{maybe_one}h = { ms => mk }\nh.delete(nil)\ndump_type(h.dup)\n"
      expect(dumped_types(source)).to eq(["Hash[String, Integer?]"])
    end
  end

  describe "Hash#compact!" do
    it "drops nil from the value, and a value-preserving `rehash` keeps it (control)" do
      expect(dumped_types("#{maybe_one}h = { a: mk, b: 2 }\nh.compact!\ndump_type(h.dup)\n"))
        .to eq(["Hash[Symbol, Integer]"])
      expect(dumped_types("#{maybe_one}h = { a: mk, b: 2 }\nh.rehash\ndump_type(h.dup)\n"))
        .to eq(["{ a: 1?, b: 2 }"])
    end
  end

  describe "a closed HashShape under a literal-key delete" do
    it "drops the key it names" do
      expect(dumped_types("h = { a: 1, b: 2 }\nh.delete(:a)\ndump_type(h.dup)\n")).to eq(["{ b: 2 }"])
    end

    it "keeps the shape when the key is absent" do
      expect(dumped_types("h = { a: 1 }\nh.delete(:z)\ndump_type(h.dup)\n")).to eq(["{ a: 1 }"])
    end

    it "drops the key under the block form, which still deletes it" do
      expect(dumped_types("h = { a: 1, b: 2 }\nh.delete(:a) { 0 }\ndump_type(h.dup)\n")).to eq(["{ b: 2 }"])
    end

    # Under `compare_by_identity` an equal String need not be the stored key, so only a Symbol key narrows.
    it "erases the shape under a String key (guard)" do
      expect(dumped_types("h = { \"a\" => 1, \"b\" => 2 }\nh.delete(\"a\")\ndump_type(h.dup)\n"))
        .to eq(["Hash[String, Integer]"])
    end

    # Guard: a read-only entry cannot be written through the shape; no source spelling builds one, so the seam is
    # asked directly.
    it "answers nothing for a read-only key (guard)" do
      shape = Rigor::Type::Combinator.hash_shape_of(
        { a: Rigor::Type::Combinator.constant_of(1) }, read_only_keys: [:a]
      )
      call = Prism.parse("h.delete(:a)").value.statements.body.first
      expect(Rigor::Inference::RemoverNarrowing.narrow_shape(shape, call)).to be_nil
      writable = Rigor::Type::Combinator.hash_shape_of({ a: Rigor::Type::Combinator.constant_of(1) })
      expect(Rigor::Inference::RemoverNarrowing.narrow_shape(writable, call)).not_to be_nil
    end

    it "erases the shape under a key nothing types (control)" do
      expect(dumped_types("h = { a: 1, b: 2 }\nh.delete(gets.to_s.to_sym)\ndump_type(h.dup)\n"))
        .to eq(["Hash[Symbol, Integer]"])
    end
  end

  # Labelled guards: which member a positional remover, `subtract` or a non-literal delete takes is not provable, so
  # each keeps today's reading.
  describe "removers that cannot narrow" do
    {
      "pop" => ["[mk, 2]", "a.pop"], "shift" => ["[2, mk]", "a.shift"], "shift(1)" => ["[mk, 2]", "a.shift(1)"],
      "slice!" => ["[mk, 2]", "a.slice!(0)"], "clear" => ["[mk, 2]", "a.clear"]
    }.each do |remover, (literal, call)|
      it "keeps the nil arm under Array##{remover} (guard)" do
        expect(dumped_types("#{maybe_one}a = #{literal}\n#{call}\ndump_type(a.dup)\n")).to eq(["Array[Integer?]"])
      end
    end

    it "keeps the nil arm under Set#subtract (guard)" do
      expect(dumped_types("#{maybe_one}s = Set[ms, \"t\"]\ns.subtract([\"t\"])\ndump_type(s.dup)\n"))
        .to eq(["Set[Dynamic[top] | String | nil]"])
    end
  end

  # Issue #2555's remover floor stays only where nothing narrows: an exact remover on a grown synthesised carrier
  # answers the precise narrowed reading.
  describe "a synthesised carrier a store has grown" do
    {
      "Array#compact!" => ["a = Array.new(n, \"a\")\na << ms\na.compact!", "Array[String]"],
      "Array#delete(nil)" => ["a = Array.new(n, \"a\")\na << nil\na.delete(nil)", "Array[String]"],
      "Array#reject!(&:nil?)" => ["a = Array.new(n, \"a\")\na << nil\na.reject!(&:nil?)", "Array[String]"],
      "Array#select!" => ["a = Array.new(n, \"a\")\na << nil\na.select! { |e| e }", "Array[String]"],
      "Hash#compact!" => ["a = { ENV[\"A\"].to_s => \"x\" }\na[\"k\"] = nil\na.compact!", "Hash[String, String]"],
      "Set#delete(nil)" => ["a = Set[\"a\"]\na << nil\na.delete(nil)", "Set[String]"]
    }.each do |remover, (body, expected)|
      it "reads the precise narrowed carrier under #{remover}" do
        expect(dumped_types("#{maybe_one}n = gets.to_i\n#{body}\ndump_type(a.dup)\n")).to eq([expected])
      end
    end

    it "keeps the floored reading under a block whose predicate it cannot read (control)" do
      source = "#{maybe_one}def foo(_x) = gets ? true : false\nn = gets.to_i\na = Array.new(n, \"a\")\na << ms\n" \
               "a.reject! { |x| foo(x) }\ndump_type(a.dup)\n"
      expect(dumped_types(source)).to eq(["Array[Dynamic[top] | String]"])
    end

    it "keeps the floored reading under a positional remover (control)" do
      expect(dumped_types("#{maybe_one}n = gets.to_i\na = Array.new(n, \"a\")\na << ms\na.pop\ndump_type(a.dup)\n"))
        .to eq(["Array[Dynamic[top] | String]"])
    end

    it "keeps reporting a stored nil a non-nil delete leaves (the #2606 true positive)" do
      expect(rules("s = Set[1]\ns << nil\ns.delete(1)\ns.each { |v| v + 1 }\n"))
        .to eq(["call.possible-nil-receiver"])
    end
  end

  # Issue #4185 — the `nil` a remover takes out is gone for every reader, whether the collection is a literal or what a
  # declared method answers.
  describe "a declared collection with optional elements" do
    let(:sig) do
      { "src.rbs" => <<~RBS }
        class Src
          def initialize: () -> void
          def mstrs: () -> Array[String?]
          def strs: () -> Array[String]
          def mh: () -> Hash[Symbol, String?]
          def mset: () -> Set[String?]
          def nil_keyed: () -> Hash[String?, Integer]
          def pad: [T] (Array[T]) -> Array[T?]
          def keep: (Array[String?]) -> Array[String?]
          def rows: () -> Array[Array[String?]]
          def items: () -> Array[String?]
          def items=: (Array[String?]) -> Array[String?]
          def fill_gaps: () -> void
          def ints: () -> Array[Integer?]
          def nils_or_strs: () -> (Array[nil] | Array[String?])
          def odd: () -> Odd
        end
        class Holder < Src
          def initialize: (Array[String?]) -> void
        end
        class Odd
          def items: () -> Array[String?]
          def reject: () { (String?) -> boolish } -> Array[String?]
        end
      RBS
    end

    def in_method(body, prelude) = "#{prelude}\ndef run\n  s = Src.new\n  #{body.gsub("\n", "\n  ")}\nend\n"

    def types(body, prelude = maybe_one) = dumped_types(in_method(body, prelude), sig: sig)

    def nil_reports(body, prelude = maybe_one) = rules(in_method(body, prelude), "call.possible", sig: sig)

    it "reports nothing on the issue's two programs at the top level" do
      source = "s = Src.new\ns.mstrs.reject(&:nil?).each { |x| x.upcase }\n" \
               "pa = s.pad(s.strs)\npa.compact!\npa.each { |x| x.upcase }\n"
      expect(rules(source, sig: sig)).to be_empty
    end

    it "still reports an element nothing removed the nil from (control)" do
      expect(nil_reports("s.mstrs.each { |x| x.upcase }")).to eq(["call.possible-nil-receiver"])
    end

    {
      "&:nil?" => "s.mstrs.reject(&:nil?)",
      "{ |x| x.nil? }" => "s.mstrs.reject { |x| x.nil? }",
      "{ |x| (x.nil?) }" => "s.mstrs.reject { |x| (x.nil?) }",
      "{ _1.nil? }" => "s.mstrs.reject { _1.nil? }",
      "{ it.nil? }" => "s.mstrs.reject { it.nil? }",
      "a safe-navigated call" => "s.mstrs&.reject(&:nil?)"
    }.each do |form, call|
      it "drops the nil under `reject` with #{form}" do
        expect(types("dump_type(#{call})")).to eq(["Array[String]"])
      end
    end

    {
      "the inverse test" => "s.mstrs.reject { |x| !x.nil? }",
      "a test of another variable" => "y = mk\ns.mstrs.reject { |_x| y.nil? }",
      "an earlier statement that rebinds the parameter" => "s.mstrs.reject { |x| x = 1; x.nil? }",
      "a safe-navigated test" => "s.mstrs.reject { |x| x&.nil? }",
      "a destructuring block" => "s.mstrs.reject { |x, _y| x.nil? }",
      "a second numbered parameter" => "s.mstrs.reject { _2.nil? }",
      "another predicate" => "s.mstrs.reject(&:empty?)"
    }.each do |form, call|
      it "keeps the nil under `reject` with #{form} (guard)" do
        expect(nil_reports("#{call}.each { |x| x.upcase }")).to include("call.possible-nil-receiver")
      end
    end

    it "drops the nil from the Hash side the block tests, and from a Set" do
      expect(types("dump_type(s.mh.reject { |_, v| v.nil? })\ndump_type(s.mh.reject { _2.nil? })\n" \
                   "dump_type(s.mh.reject { |k, _| k.nil? })\ndump_type(s.mset.reject(&:nil?))"))
        .to eq(["Hash[Symbol, String]", "Hash[Symbol, String]", "Hash[Symbol, String?]", "Array[String]"])
    end

    it "takes only the nil out of a literal, and keeps false" do
      source = "#{maybe_one}dump_type([nil, false].reject(&:nil?))\ndump_type([mk, false].reject(&:nil?))\n" \
               "dump_type({ a: mk, b: 1 }.reject { |_, v| v.nil? })\n"
      expect(dumped_types(source)).to eq(["[false]", "Array[1 | false]", "Hash[:a | :b, 1]"])
    end

    it "leaves the in-place call's own value optional" do
      expect(types("a = s.mstrs\ndump_type(a.compact!)\ndump_type(s.mstrs.reject!(&:nil?))\ndump_type(s.mh.compact!)"))
        .to all(end_with("?"))
    end

    {
      "Array#compact!" => ["mstrs", "compact!", "Array[String]"],
      "Array#reject!(&:nil?)" => ["mstrs", "reject!(&:nil?)", "Array[String]"],
      "Array#delete(nil)" => ["mstrs", "delete(nil)", "Array[String]"],
      "Hash#compact!" => ["mh", "compact!", "Hash[Symbol, String]"],
      "Set#delete(nil)" => ["mset", "delete(nil)", "Set[String]"]
    }.each do |form, (reader, call, expected)|
      it "drops the nil under #{form} on what a method of a local answers" do
        expect(types("a = s.#{reader}\na.#{call}\ndump_type(a.dup)")).to eq([expected])
      end
    end

    {
      "a size" => "n = a.size\nputs n",
      "a mapped copy" => "b = a.map { |x| x }\nputs b",
      "a filtered copy handed on" => "puts(a.select { |x| x })",
      "a first element" => "b = a.first\nputs b",
      "an instance variable of the size" => "@n = a.size",
      "a multiple assignment" => "b, *c = a\nputs b, c",
      "an array pattern" => "case a\nin [b, *] then puts b\nelse nil\nend",
      "a one-line array pattern" => "a => [b, *]\nputs b",
      "a class pattern" => "case a\nin Array then nil\nend"
    }.each do |reader, code|
      it "keeps the narrowing past #{reader}" do
        expect(types("a = s.mstrs\na.compact!\n#{code}\ndump_type(a.dup)")).to eq(["Array[String]"])
      end
    end

    it "narrows a new container built from another local, a rest target included" do
      expect(types("a = s.mstrs\nb = a.map { |x| x }\nb.compact!\ndump_type(b.dup)")).to eq(["Array[String]"])
      expect(types("a = s.mstrs\n_, *b = a\nb.compact!\ndump_type(b.dup)")).to eq(["Array[String]"])
    end

    {
      "a copy" => ["b = a", "b << nil"],
      "a self-returning call's value" => ["b = a.push(\"b\")", "b << nil"],
      "a block form that answers its receiver" => ["b = a.each { |x| x }", "b << nil"],
      "an argument" => ["", "Src.new.keep(a)"],
      "an Enumerator over it" => ["e = a.enum_for(:map!)", "e.each { nil }"],
      "an instance variable" => ["@b = a", "@b << nil"],
      "a pattern that binds it whole" => ["", "case a\nin Array => b then b << nil\nend"],
      "a pattern variable" => ["", "a => b\nb << nil"],
      "the value of a multiple assignment" => ["b = (c, = a)", "b << nil\nputs c"],
      "a tap block" => ["", "a.tap { |t| t << nil }"]
    }.each do |holder, (before, after)|
      it "does not narrow past #{holder} (guard)" do
        expect(types("a = s.mstrs\n#{before}\na.compact!\ndump_type(a.dup)\n#{after}")).to eq(["Array[String?]"])
      end
    end

    {
      "a copy" => "b = a",
      "the answer of a method given the collection" => "b = s.keep(a)",
      "the first element of a collection" => "b, = s.rows.push(a)"
    }.each do |binding, code|
      it "does not narrow #{binding} (guard)" do
        expect(types("a = s.mstrs\n#{code}\nb.compact!\ndump_type(b.dup)\na << nil")).to eq(["Array[String?]"])
      end
    end

    it "does not narrow an element a multiple assignment or a reader takes from a local (guard)" do
      tail = "b.compact!\ndump_type(b.dup)\na.each { |r| r << nil }"
      expect(types("a = s.rows\nb, = a\n#{tail}")).to eq(["Array[String?]"])
      expect(types("a = s.rows\nb, = a.reverse\n#{tail}")).to eq(["Array[String?]"])
      expect(types("a = s.rows\nb = a.fetch(0)\n#{tail}")).to eq(["Array[String?]"])
    end

    # A local bound to a value that reads a local is another name for what it reaches, unless the whole value is a new
    # container or the one answer of a method no collection has.
    describe "a local bound to a value that reads another" do
      {
        "a member of a filtered copy" => ["a = s.rows", "b = a.select { |r| r.size > 1 }.first", "a[0] << nil"],
        "a member of a literal's copy" => ["a = s.mstrs", "b = [a].dup.last", "a << nil"],
        "a Hash literal's value" => ["a = s.mstrs", "b = { k: a }.values.first", "a << nil"],
        "an Enumerator's next" => ["a = s.mstrs", "b = [a].each.next", "a << nil"],
        "a member a multiple assignment takes from a copy" => ["a = s.rows", "b, = a.sort.reverse", "a.last << nil"],
        "a member a pattern takes" => ["a = s.rows", "a => [b, *]", "a.each { |r| r << nil }"],
        "a getter read twice" => ["", "b = s.items", "s.items << nil"],
        "a getter another receiver reads too" => ["t = Src.new", "b = s.items", "t.items << nil"],
        "a getter an operator write reads too" => ["t = Src.new", "b = s.items", "t.items ||= [nil]"],
        "a getter two locals read" => ["", "b = s.mstrs\nc = s.mstrs", "c << nil"],
        "a getter whose owner refills it" => ["", "b = s.items", "s.fill_gaps"],
        "a getter whose owner is handed on" => ["", "b = s.items", "puts(s)"],
        "a getter whose owner a closure holds" => ["f = -> { s.fill_gaps }", "b = s.items", "f.call"],
        "a getter whose owner another object holds" => ["t = Holder.new(s)", "b = s.items", "t.fill_gaps"],
        "a getter whose owner has another name" => ["t = s", "b = s.items", "t.fill_gaps"],
        "a getter whose owner was built from a local" => ["a = s.strs\nt = Holder.new(a)", "b = t.items", "a << nil"],
        "a getter whose owner was given a local" => ["a = [nil, \"x\"]\ns.items = a", "b = s.items", "a << nil"],
        "a getter whose owner was given a copied local" => ["a = s.strs\nc = a\ns.keep(c)", "b = s.items", "a << nil"],
        "a getter of a getter" => ["", "b = s.odd.items", ""],
        "a getter in a selection" => ["", "b = gets ? s.items : Src.new.items", ""]
      }.each do |value, (before, binding, after)|
        it "does not narrow #{value} (guard)" do
          expect(types("#{before}\n#{binding}\nb.compact!\ndump_type(b.dup)\n#{after}"))
            .to eq(["Array[String?]"])
        end
      end

      {
        "a `while`" => "while gets\n  b = s.items\n  b.compact!\n  dump_type(b.dup)\nend",
        "an `until`" => "until gets\n  b = s.items\n  b.compact!\n  dump_type(b.dup)\nend",
        "a `for`" => "for _ in [1, 2]\n  b = s.items\n  b.compact!\n  dump_type(b.dup)\nend",
        "a block" => "2.times do\n  b = s.items\n  b.compact!\n  dump_type(b.dup)\nend"
      }.each do |place, code|
        it "does not narrow a getter's answer in #{place} (guard)" do
          expect(types(code)).to eq(["Array[String?]"])
        end
      end

      it "narrows the one answer of a method, whose owner and arguments are read only before it" do
        expect(types("s.fill_gaps\na = s.strs\nc = s.ints\nputs(a)\nb = (s.pad(a))\nb.compact!\n" \
                     "dump_type(b.dup)\nputs c"))
          .to eq(["Array[String]"])
      end

      it "keeps calling a test of the last element undecided where another name pushed a nil" do
        prelude = "def mk = gets ? 1 : nil\nBox = Data.define(:items)\n"
        member = "rows = [[mk, 2], [3]]\nb = rows.select { |r| r.size > 1 }.first\nreturn if b.nil?\n" \
                 "b.compact!\nrows.each { |r| r.push(nil) }"
        getter = "box = Box.new(items: [mk, 2])\nb = box.items\nb.compact!\nbox.items.push(nil)"
        found = [member, getter].map do |body|
          rules("#{prelude}def run\n#{body}\nputs 1 if b.fetch(-1) == nil\nb\nend\n", "flow.")
        end
        expect(found).to eq([[], []])
      end
    end

    # Ruby hands a Hash to the first target whole.
    it "does not narrow a Hash a multiple assignment hands on (guard)" do
      expect(types("a = s.mh\nb, = a\na.compact!\ndump_type(a.dup)\nb[:k] = nil")).to eq(["Hash[Symbol, String?]"])
    end

    it "does not narrow the answer of a method a signature adds to Array (guard)" do
      added = sig.merge("array.rbs" => "class Array[unchecked out Elem]\n  def mine: () -> self\nend\n")
      source = in_method("a = s.mstrs\nb = a.mine\nb.compact!\ndump_type(b.dup)\na << nil", maybe_one)
      expect(dumped_types(source, sig: added)).to eq(["Array[String?]"])
    end

    it "does not narrow a chain of two methods the project adds to Array (guard)" do
      expect(types("a = s.mstrs\nb = a.mine.mine\nb.compact!\ndump_type(b.dup)\na << nil",
                   "class Array\n  def mine = self\nend")).to eq(["Array[String?]"])
    end

    it "narrows a union of Arrays a multiple assignment reads, which hands on its elements" do
      expect(types("a = gets ? Src.new.mstrs : Src.new.ints\na.compact!\nb, = a\nputs b\ndump_type(a.dup)"))
        .to eq(["Array[Integer] | Array[String]"])
    end

    it "keeps a Hash's key type under a one-parameter `nil?` test (guard)" do
      expect(types("h = s.nil_keyed\nh.reject!(&:nil?)\ndump_type(h.dup)")).to eq(["Hash[String?, Integer]"])
    end

    it "keeps what `reject` answers when it is no collection's or holds only nil (guard)" do
      expect(types("dump_type(s.odd.reject(&:nil?))")).to eq(["Array[String?]"])
      expect(types("dump_type(s.nils_or_strs.reject(&:nil?))")).to eq(["Array[String] | Array[nil]"])
    end

    it "types no receiver for a `reject` without one (guard)" do
      tracer = Rigor::Inference::FallbackTracer.new
      Rigor::Scope.empty.type_of(Prism.parse("reject(&:nil?)").value.statements.body.first, tracer: tracer)
      expect(tracer.kinds).to eq([Prism::CallNode])
    end

    it "keeps the nil under `reject` on a Set where the project defines it (guard)" do
      expect(types("dump_type(s.mset.reject(&:nil?))", "class Set\n  def reject = to_a\nend"))
        .to eq(["Array[String?]"])
    end

    it "counts a keyed delete as a filter, which a read inside a write's value stops (guard)" do
      expect(dumped_types("h = { a: 1, b: 2 }\nn = h.map { |_, v| v }\nh.delete(:a)\ndump_type(h.dup)\nputs n\n"))
        .to eq(["Hash[Symbol, Integer]"])
    end

    it "keeps a Hash value precise past a mutator that writes none (control)" do
      expect(types("h = s.mh\nh.compact!\nh.shift\nh.delete(:a)\nh.transform_keys!(&:to_sym)\ndump_type(h.dup)"))
        .to eq(["Hash[Symbol, String]"])
    end

    it "does not narrow the answer of a method the project adds to Array (guard)" do
      expect(types("a = s.mstrs\na.compact!\ndump_type(a.dup)", "class Array\n  def mstrs = self\nend"))
        .to eq(["Array[String?]"])
    end

    {
      "`<<`" => ["mstrs", "a << nil"],
      "`push` of an optional" => ["mstrs", "a.push(ms)"],
      "`concat`" => ["mstrs", "a.concat([nil])"],
      "an index write" => ["mh", "a[:k] = nil"],
      "a Set's `add`" => ["mset", "a.add(nil)"]
    }.each do |store, (reader, call)|
      it "brings the nil back after #{store}" do
        remover = reader == "mset" ? "delete(nil)" : "compact!"
        expect(types("a = s.#{reader}\na.#{remover}\n#{call}\ndump_type(a.dup)").first).to match(/nil\]|\?\]/)
      end
    end

    it "brings the nil back after a store in a block (guard)" do
      expect(types("a = s.mstrs\na.compact!\n1.times { a << nil }\ndump_type(a.dup)\nh = Src.new.mh\nh.compact!\n" \
                   "1.times { h[:k] = nil }\ndump_type(h.dup)")).to eq(["Array[String?]", "Hash[Symbol, String?]"])
    end

    it "does not bring it back after a store that holds none (control)" do
      expect(types("a = s.mstrs\na.compact!\na << \"b\"\ndump_type(a.dup)\n" \
                   "h = Src.new.mh\nh.compact!\nh[:k] = \"b\"\ndump_type(h.dup)")).to eq(["Array[String]",
                                                                                          "Hash[Symbol, String]"])
    end

    it "brings a nil key back after a store under one" do
      expect(types("h = s.nil_keyed\nh.delete(nil)\ndump_type(h.dup)\nh[nil] = 1\ndump_type(h.dup)"))
        .to eq(["Hash[String, Integer]", "Hash[String?, Integer]"])
    end

    it "leaves a Hash value gradual after a store whose values it does not read" do
      expect(types("h = s.mh\nh.compact!\nh.merge!(a: nil)\ndump_type(h.dup)"))
        .to eq(["Hash[Symbol, Dynamic[top] | String]"])
    end

    {
      "an `if`" => ["a.compact! if gets", "Array[String?] | Array[String]"],
      "a loop" => ["while gets\n  a.compact!\nend", "Array[String?] | Array[String]"],
      "a block" => ["1.times { a.compact! }", "Array[String?]"],
      "a rescued body" => ["begin\n  Integer(gets)\n  a.compact!\nrescue ArgumentError\n  nil\nend", "Dynamic[top]"]
    }.each do |place, (code, expected)|
      it "keeps the nil when the remover sits in #{place} and may not run (guard)" do
        expect(types("a = s.mstrs\n#{code}\ndump_type(a.dup)")).to eq([expected])
      end
    end

    it "does not narrow an instance variable (guard)" do
      expect(types("@a = s.mstrs\n@a.compact!\ndump_type(@a.dup)")).to eq(["Array[String?]"])
    end

    describe "a project that redefines the method" do
      let(:forms) do
        {
          compact: "a = s.mstrs\na.compact!\ndump_type(a.dup)",
          reject: "dump_type(s.mstrs.reject(&:nil?))",
          reject_block: "dump_type(s.mstrs.reject { |x| x.nil? })",
          reject_bang: "a = s.mstrs\na.reject!(&:nil?)\ndump_type(a.dup)"
        }
      end

      {
        "`compact!` on Array" => ["class Array\n  def compact! = self\nend", :compact],
        "`compact!` in a refinement" => ["module R\n  refine(Array) { def compact! = self }\nend\nusing R", :compact],
        "`reject` on Array" => ["class Array\n  def reject = dup\nend", :reject],
        "`nil?` on NilClass, under `reject`" => ["class NilClass\n  def nil? = false\nend", :reject],
        "`nil?` on NilClass, under `reject!`" => ["class NilClass\n  def nil? = false\nend", :reject_bang],
        "`nil?` in a refinement" => ["module R\n  refine(NilClass) { def nil? = false }\nend\nusing R", :reject_block]
      }.each do |redefinition, (prelude, form)|
        it "keeps its reading with #{redefinition} (guard)" do
          expect(types(forms.fetch(form), prelude)).to eq(["Array[String?]"])
        end
      end

      it "still narrows where another class defines `nil?` (control)" do
        expect(types("dump_type(s.mstrs.reject(&:nil?))", "class Blank\n  def nil? = true\nend"))
          .to eq(["Array[String]"])
      end
    end
  end

  # The cases `a` to `c` of issue #4185's second comment.
  describe "a literal read by destructuring" do
    {
      "a multiple assignment after reject!" => "list.reject!(&:nil?)\n  first, = list\n  first.succ",
      "a multiple assignment after shift" => "list.shift\n  first, = list\n  first.succ",
      "a pattern after compact!" => "list.compact!\n  case list\n  in [x] then x.succ\n  else 0\n  end",
      "an iterator after shift" => "list.shift\n  list.each { |e| e.succ }"
    }.each do |form, body|
      it "reports nothing in #{form}" do
        expect(rules("def run\n  list = [nil, 1]\n  #{body}\nend\n")).to be_empty
      end
    end

    it "takes the nil out with the end it sat at, and only then" do
      source = "#{maybe_one}a = [mk, 2]\na.shift\ndump_type(a.dup)\nb = [2, mk]\nb.pop\ndump_type(b.dup)\n" \
               "c = [nil, mk]\nc.shift\ndump_type(c.dup)\n"
      expect(dumped_types(source)).to eq(["Array[Integer]", "Array[Integer]", "Array[Integer?]"])
    end

    it "keeps the nil a loop may not have shifted off (guard)" do
      source = "def run\n  list = [nil, 1]\n  list.shift while gets\n  dump_type(list.dup)\nend\n"
      expect(dumped_types(source).first).to match(/nil|\?/)
    end
  end
end
