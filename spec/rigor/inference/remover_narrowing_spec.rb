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

    # The element a call's answer keeps is gradual: another name may put the `nil` back.
    {
      "Array#compact!" => ["mstrs", "compact!", "Array[Dynamic[top] | String]"],
      "Array#reject!(&:nil?)" => ["mstrs", "reject!(&:nil?)", "Array[Dynamic[top] | String]"],
      "Array#delete(nil)" => ["mstrs", "delete(nil)", "Array[Dynamic[top] | String]"],
      "Hash#compact!" => ["mh", "compact!", "Hash[Symbol, Dynamic[top] | String]"],
      "Hash#delete(nil)" => ["nil_keyed", "delete(nil)", "Hash[Dynamic[top] | String, Integer]"],
      "Set#delete(nil)" => ["mset", "delete(nil)", "Set[Dynamic[top] | String]"]
    }.each do |form, (reader, call, expected)|
      it "leaves the element gradual under #{form} on what a method answers" do
        expect(types("a = s.#{reader}\na.#{call}\ndump_type(a.dup)")).to eq([expected])
      end
    end

    {
      "a getter of a getter" => "b = s.odd.items",
      "a selection of answers" => "b = gets ? s.items : s.mstrs",
      "a method given another local" => "a = s.strs\nb = s.pad(a)",
      "a member of a filtered copy" => "a = s.rows\nb = a.select { |r| r.size > 1 }.first",
      "a member of a literal's copy" => "a = s.mstrs\nb = [a].dup.last",
      "an Enumerator's next" => "a = s.mstrs\nb = [a].each.next",
      "a self-returning call" => "a = s.mstrs\nb = a.push(\"b\")",
      "a method the project adds to Array" => "a = s.mstrs\nb = a.mine",
      "an `||=` of an answer" => "b = nil\nb ||= s.mstrs",
      "an `&&=` of an answer" => "b = []\nb &&= s.mstrs",
      "a write whose value an instance variable takes" => "@b = b = [ms, \"b\"]",
      "a copy an instance variable takes" => "a = s.mstrs\n@b = b = a.map { |x| x }",
      "a Data member named as a core method" => "t = Table.new(keys: [1], values: [ms, \"b\"])\nb = t.values"
    }.each do |value, code|
      it "leaves the element gradual in #{value}" do
        prelude = "#{maybe_one}Table = Data.define(:keys, :values)\nclass Array\n  def mine = self\nend"
        expect(types("#{code}\nb.compact!\ndump_type(b.dup)", prelude)).to eq(["Array[Dynamic[top] | String]"])
      end
    end

    # No value read a local there, so the other filters' scan narrows too, and a test for `nil` adds none back.
    {
      "a call on a new object" => "b = Src.new.items",
      "an instance variable" => "@b = s.mstrs\nb = @b",
      "a multiple assignment from a call" => "b, _c = Src.new.items, 1"
    }.each do |value, code|
      it "keeps dropping the nil in #{value}" do
        expect(types("#{code}\nb.compact!\ndump_type(b.dup)")).to eq(["Array[String]"])
        expect(nil_reports("#{code}\nb.compact!\nb.each { |v| puts 1 if v.nil?; v.upcase }")).to be_empty
      end
    end

    it "does not nest the floor in an element that already holds it" do
      expect(types("a = s.mstrs | []\na.compact!\ndump_type(a.dup)")).to eq(["Array[Dynamic[top] | String]"])
    end

    # Each program is correct: the element is a String, and a floor wrapped around `String` picked the overload, or
    # the constant answer, of another type.
    {
      "a MatchData index" => "a.map { |x| /(x)/.match(x)[1] }",
      "`Array()`" => "a.map { |x| Array(x).first.upcase }",
      "`nil ===`" => "puts 1 if nil === a.fetch(0)",
      "`false |`" => "puts 1 if false | a.fetch(0)",
      "`== nil`, `nil ==` and `nil?`" =>
        "puts 1 if a.fetch(0) == nil\nputs 1 if nil == a.fetch(0)\nputs 1 if a.fetch(0).nil?",
      "`!`, `is_a?` and `NilClass ===`" =>
        "puts 1 if !a.fetch(0)\nputs 1 if a.fetch(0).is_a?(NilClass)\nputs 1 if NilClass === a.fetch(0)",
      "`include?`, `any?` and `index`" =>
        "puts 1 if a.include?(nil)\nputs 1 if a.any?(&:nil?)\nputs 1 if a.index(nil)\nputs 1 if a.all?",
      "a `case`" => "case a.fetch(0)\nwhen nil then puts 1\nend\ncase a\nin [nil, *] then puts 1\nelse puts 2\nend"
    }.each do |use, code|
      it "reports and folds nothing for #{use} on an element left gradual" do
        source = in_method("a = s.mstrs\na.compact!\n#{code}", maybe_one)
        expect(rules(source, "", sig: sig).reject { |rule| rule.to_s.start_with?("dump") }).to be_empty
      end
    end

    it "folds no test on a Set element or a Hash value left gradual" do
      source = in_method("t = s.mset\nt.delete(nil)\nt.each { |x| puts 1 if nil === x }\nh = s.mh\nh.compact!\n" \
                         "h.each_value { |v| p 1 if false | v }\nputs 1 if h.fetch(:a).nil?\nputs 1 if h.value?(nil)",
                         maybe_one)
      expect(rules(source, "", sig: sig)).to be_empty
    end

    it "types a Regexp test of an element left gradual as for any argument" do
      expect(types("a = s.mstrs\na.compact!\na.each { |x| dump_type(/x/.match?(x)) }\n" \
                   "a.each { |x| dump_type(/x/ =~ x) }")).to eq(["bool", "Integer?"])
    end

    {
      "`<<`" => "a = s.mstrs\na.compact!\na << nil\na.each { |x| x.upcase }",
      "an index write" => "a = s.mstrs\na.compact!\na[0] = nil\na.each { |x| x.upcase }",
      "a Hash write" => "h = s.mh\nh.compact!\nh[:z] = nil\nh.each_value { |x| x.upcase }"
    }.each do |store, code|
      it "reports a nil #{store} stores in a collection left gradual" do
        expect(nil_reports(code)).to eq(["call.possible-nil-receiver"])
      end
    end

    # Ruby takes each of these branches: another name of the collection pushed a `nil` after the remover.
    describe "a test for a nil another name put back" do
      let(:prelude) do
        <<~RUBY
          def mk = gets ? 1 : nil
          Table = Data.define(:keys, :values)
          Box = Struct.new(:items) do
            def wrapper = Wrap.new(self)
          end
          Wrap = Struct.new(:box) do
            def fill = box.items.push(nil)
          end
          def take(list) = list.size < 3 ? list : list.first(3)
          def refill = @box.items.push(nil)
        RUBY
      end

      {
        "a Data member named as a core method" =>
          "t = Table.new(keys: [1], values: [mk, 2])\nseen = t.values\nkept = t.values\nkept.compact!\nseen.push(nil)",
        "a method that answers its argument" => "a = [mk, 2]\nkept = take(a)\nkept.compact!\na << nil",
        "an object that keeps the owner" =>
          "box = Box.new([mk, 2])\nw = box.wrapper\nkept = box.items\nkept.compact!\nw.fill",
        "a Struct's `to_h`" =>
          "box = Box.new([mk, 2])\nh = box.to_h\nkept = box.items\nkept.compact!\nh[:items] << nil",
        "an instance variable's owner" =>
          "@box = Box.new([mk, 2])\nbox = @box\nkept = box.items\nkept.compact!\nrefill",
        "a remover in a condition" =>
          "box = Box.new([mk, 2])\nbox.to_h[:items].push(nil) if (kept = box.items) && kept.compact!",
        "a member of a filtered copy" =>
          "rows = [[mk, 2], [3]]\nkept = rows.select { |r| r.size > 1 }.first\nreturn if kept.nil?\nkept.compact!\n" \
          "rows.each { |r| r.push(nil) }",
        "a getter read twice" => "box = Box.new([mk, 2])\nkept = box.items\nkept.compact!\nbox.items.push(nil)"
      }.each do |holder, body|
        it "folds nothing through #{holder}" do
          source = "#{prelude}def run\n#{body}\nputs 1 if kept.fetch(-1) == nil\nputs 1 if kept.last.nil?\nkept\nend\n"
          expect(rules(source, "")).not_to include("flow.always-truthy-condition", "call.possible-nil-receiver")
        end
      end
    end

    {
      "a getter read in a block" => "[s].each do |t|\n  a = t.mstrs\n  a.compact!\n  a.each { |x| x.upcase }\nend",
      "a getter read elsewhere too" => "puts s.mstrs.size\na = s.mstrs\na.compact!\na.each { |x| x.upcase }",
      "a Hash getter" => "h = s.mh\nh.compact!\nh.each_value { |x| x.upcase }\nputs s.mh.size"
    }.each do |place, code|
      it "reports no nil the remover took out of #{place}" do
        expect(nil_reports(code)).to be_empty
      end
    end

    {
      "a literal" => "a = [ms, \"b\"]",
      "a literal a selection picks" => "a = gets ? [ms, \"b\"] : [\"c\", ms]",
      "a core constructor" => "a = Array.new(2, ms)",
      "a literal after a nil" => "a = nil\na = [ms, \"b\"]",
      "a literal under a condition" => "a = ([ms, \"b\"] if gets)\nreturn if a.nil?",
      "a literal an operator write adds to" => "a = [ms]\na += [ms, \"b\"]",
      "a literal beside an index write" => "a = [ms, \"b\"]\nh = {}\nh[:k] ||= 1\nh[:k] += 1",
      "a new container of a core collection" => "b = s.mstrs\na = b.map { |x| x }",
      "a new container in parentheses" => "a = (s.mstrs.map { |x| x })"
    }.each do |value, code|
      it "drops the nil from #{value}, which has one name" do
        expect(types("#{code}\na.compact!\ndump_type(a.dup)")).to eq(["Array[String]"])
      end
    end

    it "drops the nil from a parameter, and leaves it gradual where the body reads it into a value" do
      source = "class C\n  def one(xs)\n    xs.compact!\n    dump_type(xs.dup)\n  end\n\n  " \
               "def two(xs)\n    n = xs.size\n    xs.compact!\n    dump_type(xs.dup)\n    n\n  end\nend\n"
      signature = "class C\n  def one: (Array[String?]) -> void\n  def two: (Array[String?]) -> Integer\nend\n"
      expect(dumped_types(source, sig: { "c.rbs" => signature }))
        .to eq(["Array[String]", "Array[Dynamic[top] | String]"])
    end

    it "leaves a copy gradual where the project defines the method that made it" do
      expect(types("b = s.mstrs\na = b.map { |x| x }\na.compact!\ndump_type(a.dup)",
                   "class Array\n  def map = self\nend")).to eq(["Array[Dynamic[top] | String]"])
    end

    it "leaves a copy gradual where only a signature outside Ruby's own declares the method that made it" do
      own = { "own.rbs" => "class Array[unchecked out Elem]\n  def dup: () -> self\n  def keep_me: () -> self\nend\n" \
                           "class Set[unchecked out A]\n  def dup: () -> self\nend\n" }
      body = "a = s.mstrs.dup\na.compact!\ndump_type(a.dup)\nb = s.mstrs.keep_me\nb.compact!\n" \
             "dump_type(b.dup)\nc = s.mset.dup\nc.delete(nil)\ndump_type(c.dup)"
      expect(dumped_types(in_method(body, maybe_one), sig: sig.merge(own)))
        .to eq(["Array[Dynamic[top] | String]", "Array[Dynamic[top] | String]", "Set[Dynamic[top] | String]"])
    end

    it "drops the nil from a copy of a Set" do
      expect(types("a = s.mset.dup\na.delete(nil)\ndump_type(a.dup)")).to eq(["Set[String]"])
    end

    {
      "a later write" => "b = s.items",
      "a write in one arm of an `if`" => "b = s.items if gets"
    }.each do |place, write|
      it "forgets that a local held a new container at #{place}" do
        expect(types("a = s.mstrs\nb = a.dup\n#{write}\nb.compact!\ndump_type(b.dup)"))
          .to eq(["Array[Dynamic[top] | String]"])
      end
    end

    {
      "a size" => "n = a.size\nputs n",
      "a popped element" => "n = a.pop\nputs n",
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
        expect(types("a = [ms, \"b\", ms]\na.compact!\n#{code}\ndump_type(a.dup)")).to eq(["Array[String]"])
      end
    end

    # A collection this body hands on keeps its earlier reading, and with it a true report.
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
      "a tap block" => ["", "a.tap { |t| t << nil }"],
      "a method no core collection has" => ["b = a.mine", "b << nil"],
      "a closure" => ["", "f = -> { a << nil }\nf.call"]
    }.each do |holder, (before, after)|
      it "does not narrow past #{holder} (guard)" do
        expect(types("a = s.mstrs\n#{before}\na.compact!\ndump_type(a.dup)\n#{after}")).to eq(["Array[String?]"])
      end
    end

    {
      "a copy" => ["a = s.mstrs", "b = a"],
      "a copy a selection picks" => ["a = s.mstrs", "b = gets ? a : Src.new.mstrs"],
      "a member a multiple assignment takes" => ["a = s.rows", "b, = a"],
      "a member a multiple assignment takes from a copy" => ["a = s.rows", "b, = a.sort.reverse"],
      "a member a pattern takes" => ["a = s.rows", "a => [b, *]"],
      "the rest of a multiple assignment" => ["a = s.mstrs", "_, *b = a"]
    }.each do |value, (before, binding)|
      it "does not narrow #{value} (guard)" do
        expect(types("#{before}\n#{binding}\nb.compact!\ndump_type(b.dup)\na.clear")).to eq(["Array[String?]"])
      end
    end

    it "leaves a filter that reads more than the nil as it was on a method's answer (control)" do
      expect(types("a = Src.new.mstrs\na.select! { |x| x }\ndump_type(a.dup)")).to eq(["Array[String]"])
    end

    it "keeps the true report through a copy" do
      source = "def run\n  a = [nil, 1]\n  b = a\n  a.compact!\n  b << nil\n  a.each { |x| x.succ }\nend\n"
      expect(rules(source)).to eq(["call.possible-nil-receiver"])
    end

    # Ruby hands a Hash to the first target whole.
    it "does not narrow a Hash a multiple assignment hands on (guard)" do
      expect(types("a = s.mh\nb, = a\na.compact!\ndump_type(a.dup)\nb[:k] = nil")).to eq(["Hash[Symbol, String?]"])
    end

    it "narrows a union of Arrays a multiple assignment reads, which hands on its elements" do
      expect(types("a = gets ? Src.new.mstrs : Src.new.ints\na.compact!\nb, = a\nputs b\ndump_type(a.dup)"))
        .to eq(["Array[Dynamic[top] | Integer] | Array[Dynamic[top] | String]"])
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
      expect(types("h = s.mh.select { |_, v| v != \"c\" }\nh.compact!\nh.shift\n" \
                   "h.delete(:a)\nh.transform_keys!(&:to_sym)\ndump_type(h.dup)"))
        .to eq(["Hash[Symbol, String]"])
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
                   "1.times { h[:k] = nil }\ndump_type(h.dup)"))
        .to eq(["Array[Dynamic[top] | String | nil]", "Hash[Symbol, String?]"])
    end

    it "does not bring it back after a store that holds none (control)" do
      expect(types("a = s.mstrs.map { |x| x }\na.compact!\na << \"b\"\ndump_type(a.dup)\n" \
                   "h = s.mh.reject { |_, v| v == \"c\" }\nh.compact!\nh[:k] = \"b\"\ndump_type(h.dup)"))
        .to eq(["Array[String]", "Hash[Symbol, String]"])
    end

    it "brings a nil key back after a store under one" do
      expect(types("h = s.nil_keyed.select { |_, v| v > 1 }\nh.delete(nil)\ndump_type(h.dup)\n" \
                   "h[nil] = 1\ndump_type(h.dup)"))
        .to eq(["Hash[String, Integer]", "Hash[String?, Integer]"])
    end

    it "leaves a Hash value gradual after a store whose values it does not read" do
      expect(types("h = s.mh.select { |_, v| v != \"c\" }\nh.compact!\nh.merge!(a: nil)\ndump_type(h.dup)"))
        .to eq(["Hash[Symbol, Dynamic[top] | String]"])
    end

    # The rescued body's `Dynamic[top]` is issue #4562's, and older than this narrowing.
    {
      "an `if`" => ["a.compact! if gets", "Array[Dynamic[top] | String] | Array[String?]"],
      "a loop" => ["while gets\n  a.compact!\nend", "Array[Dynamic[top] | String] | Array[String?]"],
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
