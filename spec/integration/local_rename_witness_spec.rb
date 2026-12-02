# frozen_string_literal: true

require "spec_helper"
require "rigor/language_server"
require_relative "../support/ruby_run"

# Issue #3565 (#2730 R1) — ADR-136 WD9 gates 3, 4 and 5 for local rename, and a Ruby witness for each refusal.
#
# Every fixture is a runnable program. An accepted rename runs before and after under the suite's own Ruby and must
# print the same; a refused one is edited the way a rename without the refusal would edit it (every occurrence
# replaced), and Ruby shows that program prints something else or does not run.
module LocalRenameWitness
  # `anchor` is a substring whose first byte is the cursor: the first occurrence of it in the source.
  Accepted = Struct.new(:label, :source, :anchor, :new_name)
  Refused = Struct.new(:label, :source, :anchor, :new_name, :code)
end

RSpec.describe Rigor::LanguageServer::LocalRename do # rubocop:disable RSpec/SpecFilePathFormat
  def offset_of(source, anchor) = source.b.index(anchor.b) || raise("no #{anchor.inspect} in the fixture")

  def run_ruby(source)
    Dir.mktmpdir("rigor-local-rename-") do |dir|
      path = File.join(dir, "fixture.rb")
      File.binwrite(path, source)
      out, _err, status = RubyRun.capture(path)
      [out, status.success?]
    end
  end

  # What a rename that refused nothing would write: the new name at every occurrence of the binding, a shorthand
  # `x:` expanded. It shares the occurrence list with the implementation and none of its checks.
  def unchecked_rename(source, offset, new_name)
    bytes = source.b
    binding = Rigor::Reflection::LocalBinding.at(Prism.parse(bytes).value, offset)
    binding.occurrences.reverse_each do |occ|
      if shorthand?(bytes, occ)
        bytes[occ.end_offset + 1, 0] = " #{new_name}".b
      else
        bytes[occ.start_offset...occ.end_offset] = new_name.b
      end
    end
    bytes
  end

  # `x:` with the local as its implicit value: a read whose node spans the colon, or a pattern target before one.
  def shorthand?(bytes, occ)
    return false unless bytes.byteslice(occ.end_offset, 2).match?(/\A:(?!:)/n)

    occ.role == :target || occ.node.location.slice.end_with?(":")
  end

  # Gate 4, independently of `LocalRename::Isomorphism`: the edited tree has the original's node classes in the
  # original's order (a shorthand's `ImplicitNode` aside), and its bindings have the original's scopes, roles and
  # depths with only the renamed binding's name changed.
  def node_classes(root)
    classes = []
    queue = [root]
    until queue.empty?
      node = queue.shift
      classes << node.class unless node.is_a?(Prism::ImplicitNode)
      queue.unshift(*node.compact_child_nodes)
    end
    classes
  end

  def binding_shapes(root)
    Rigor::Reflection::LocalBinding.index(root).map do |binding|
      [binding.name, binding.scope_node.class, binding.kind, binding.occurrences.map { |occ| [occ.role, occ.depth] }]
    end
  end

  def renamed_back_offset(plan)
    edit = plan.edits.first
    edit.start_offset + (edit.start_offset == edit.end_offset ? 1 : 0)
  end

  ok = LocalRenameWitness::Accepted.method(:new)
  no = LocalRenameWitness::Refused.method(:new)

  accepted = [
    ok.call("a local read in an interpolation", <<~'RUBY', "count", "total"),
      count = 2
      count += 1
      puts "count is #{count}"
    RUBY
    ok.call("a block parameter, and a write to an outer local from the block", <<~RUBY, "n|", "item"),
      sum = 0
      [1, 2, 3].each { |n| sum += n }
      p sum
    RUBY
    ok.call("an outer local captured two blocks deep", <<~RUBY, "sum", "acc"),
      sum = 0
      [[1, 2], [3]].each { |row| row.each { |n| sum += n } }
      p sum
    RUBY
    ok.call("shorthand hash, keyword argument and hash pattern", <<~RUBY, "x = 1", "value"),
      def show(x:) = p(x)
      x = 1
      h = {x:}
      show(x:)
      case h
      in {x:}
        p x
      end
      p h
    RUBY
    ok.call("a local declared only by a shorthand pattern", <<~RUBY, "name:}", "label"),
      case {name: "a"}
      in {name:}
        puts name
      end
    RUBY
    ok.call("multiple assignment, a splat and an operator write", <<~RUBY, "rest", "tail"),
      first, *rest = [1, 2, 3]
      rest ||= []
      rest &&= rest + [first]
      p rest
    RUBY
    ok.call("a rescue target", <<~RUBY, "e\n", "error"),
      begin
        raise "boom"
      rescue => e
        puts e.message
      end
    RUBY
    ok.call("a for index, which outlives the loop", <<~RUBY, "i ", "index"),
      for i in [1, 2] do end
      p i
    RUBY
    ok.call("a lambda parameter and a default that reads an outer local", <<~RUBY, "base", "start"),
      base = 10
      add = ->(n, by = base) { n + by }
      p add.call(1), add.(1, 2)
    RUBY
    ok.call("a positional parameter", <<~RUBY, "a,", "first"),
      def f(a, b = a, *c, **d, &e) = [a, b, c, d, e&.call]
      p f(1), f(1, 2, 3, k: 4) { 5 }
    RUBY
    ok.call("an optional parameter", <<~RUBY, "b =", "second"),
      def f(a, b = a, *c, **d, &e) = [a, b, c, d, e&.call]
      p f(1), f(1, 2, 3, k: 4) { 5 }
    RUBY
    ok.call("a rest parameter", <<~RUBY, "c,", "others"),
      def f(a, b = a, *c, **d, &e) = [a, b, c, d, e&.call]
      p f(1), f(1, 2, 3, k: 4) { 5 }
    RUBY
    ok.call("a keyword-rest parameter", <<~RUBY, "d,", "options"),
      def f(a, b = a, *c, **d, &e) = [a, b, c, d, e&.call]
      p f(1), f(1, 2, 3, k: 4) { 5 }
    RUBY
    ok.call("a block parameter of a def", <<~RUBY, "e)", "blk"),
      def f(a, b = a, *c, **d, &e) = [a, b, c, d, e&.call]
      p f(1), f(1, 2, 3, k: 4) { 5 }
    RUBY
    ok.call("a pinned local in a pattern", <<~RUBY, "expected", "wanted"),
      expected = 2
      case 2
      in ^expected then puts "same"
      end
      case [1, 3]
      in [_, ^(expected + 1)] then puts "next"
      end
    RUBY
    ok.call("pattern captures: array, find, alternative-free guard, rightward", <<~RUBY, "x,", "head"),
      case [1, [2, 3]]
      in [x, [*, 3] => tail] if x < 2
        p x, tail
      end
      {k: 1} => {k: x}
      p x
    RUBY
    ok.call("the word in a string, a heredoc, a symbol, a comment and after __END__", <<~'RUBY', "x = ", "y"),
      x = "v" # x is the value
      puts "x", 'x', :x, "#{x} x", <<~TEXT
        x is #{x}
      TEXT
      puts DATA.read
      __END__
      x
    RUBY
    ok.call("multibyte names on a multibyte line", <<~RUBY, "名前", "ラベル"),
      名前 = "あ😀"; puts 名前 + "😀" + 名前
    RUBY
    ok.call("the new name is a parameter of a sibling block", <<~RUBY, "b|", "a"),
      [1].each { |a| p a }
      [2].each { |b| p b }
    RUBY
    ok.call("a block-local variable", <<~RUBY, "x| x", "y"),
      x = 1
      [2].each { |n; x| x = n; p x }
      p x
    RUBY
    ok.call("a nested def's parameter of the same name is another binding", <<~RUBY, "x = 1", "y"),
      x = 1
      def twice(x) = x * 2
      p twice(x)
    RUBY
    ok.call("defined? on the local", <<~RUBY, "x = 1", "y"),
      x = 1
      p defined?(x), defined?(z)
    RUBY
    ok.call("destructuring block parameters", <<~RUBY, "b, c)", "second"),
      [[1, [2, 3]]].each { |a, (b, c)| p a + b + c }
    RUBY
    ok.call("a class-body local a define_method block captures", <<~RUBY, "greeting", "text"),
      class Greeter
        greeting = "hi"
        define_method(:greet) { greeting }
      end
      puts Greeter.new.greet
    RUBY
    ok.call("a method of the old name stays a method call", <<~RUBY, "x = 1", "y"),
      def x = 9
      x = 1
      p x, x(), self.x
    RUBY
    ok.call("the new name is called only with a receiver or inside a nested def", <<~RUBY, "x = 1", "helper"),
      def helper = 7
      def other = helper
      x = 1
      p x, other, self.helper
    RUBY
    ok.call("implicit block parameters beside the local", <<~RUBY, "x = 1", "y"),
      x = 1
      p [1].map { it + x }, [1].map { _1 + x }
    RUBY
    ok.call("a local assigned in a condition and read after it", <<~RUBY, "m =", "found"),
      if (m = "ab".match(/b/))
        puts m[0]
      end
      p m.nil?
    RUBY
    ok.call("a block parameter that already shadows nothing it uses", <<~RUBY, "n|", "seen"),
      seen = 0
      [1, 2].each { |n| p n }
      p seen
    RUBY
    ok.call("a method of the new name called before the local exists", <<~RUBY, "x = 2", "helper"),
      def helper = 1
      def f
        a = helper()
        x = 2
        a + x
      end
      p f
    RUBY
    ok.call("a scope that calls class_eval and instance_eval with a block", <<~RUBY, "greeting", "text"),
      greeting = "hi"
      String.class_eval { define_method(:greet) { greeting + self } }
      puts "!".greet, Object.new.instance_eval { greeting }
    RUBY
    ok.call("the new name is a method the local is only ever an argument of", <<~RUBY, "x = 1", "puts"),
      x = 1
      puts x
    RUBY
    ok.call("a lexer-sensitive read", <<~RUBY, "x = 4", "y")
      x = 4
      p x /2
      p x [0]
      p(x ? 1 : 2)
    RUBY
  ]

  refused = [
    no.call("a scope that reads the local through binding", <<~RUBY, "x = 1", "y", "local.reflective"),
      x = 1
      p binding.local_variable_get(:x)
    RUBY
    no.call("a scope that evaluates a string", <<~RUBY, "x = 1", "y", "local.reflective"),
      x = 1
      p eval("x + 1")
    RUBY
    no.call("a scope that lists its locals", <<~RUBY, "x = 1", "y", "local.reflective"),
      x = 1
      p local_variables, x
    RUBY
    no.call("a block in the scope that evaluates a string", <<~RUBY, "x = 1", "y", "local.reflective"),
      def f
        x = 1
        [1].map { |n| eval("x + n") }
      end
      p f
    RUBY
    no.call("binding reached through send", <<~RUBY, "x = 1", "y", "local.reflective"),
      x = 1
      p send(:binding).local_variable_get(:x)
    RUBY
    no.call("eval reached through a method handle", <<~RUBY, "x = 1", "y", "local.reflective"),
      x = 1
      p method(:eval).call("x")
    RUBY
    no.call("a top-level local read through TOPLEVEL_BINDING", <<~RUBY, "x = 1", "y", "local.reflective"),
      x = 1
      def peek = TOPLEVEL_BINDING.local_variable_get(:x)
      p peek, x
    RUBY
    no.call("a string given to instance_eval", <<~RUBY, "x = 1", "y", "local.reflective"),
      x = 1
      p Object.new.instance_eval("x + 1")
    RUBY
    no.call("a named capture in a regexp with an escape", <<~'RUBY', "year,", "y", "local.named-capture"),
      if /\A(?<year>\d+)\z/ =~ "2026"
        p year, $~[:year]
      end
    RUBY
    no.call("eval reached through send with a string name", <<~RUBY, "x = 1", "y", "local.reflective"),
      x = 1
      p send("eval", "x + 1")
    RUBY
    no.call("a top-level local read through Object::TOPLEVEL_BINDING", <<~RUBY, "x = 1", "y", "local.reflective"),
      x = 1
      def peek = Object::TOPLEVEL_BINDING.local_variable_get(:x)
      p peek, x
    RUBY
    no.call("super inside a def named eval", <<~RUBY, "total = 42", "sum", "local.reflective"),
      class Sandbox
        def eval(code)
          total = 42
          super
        end
      end
      p Sandbox.new.eval("total")
    RUBY
    no.call("super inside a def named instance_eval", <<~RUBY, "code,", "source", "local.reflective"),
      class Box
        def instance_eval(code, *rest)
          super
        end
      end
      p Box.new.instance_eval("code.size")
    RUBY
    no.call("super() inside a def named binding", <<~RUBY, "total = 42", "sum", "local.reflective"),
      class Frame
        def binding
          total = 42
          super()
        end
      end
      p Frame.new.binding.local_variable_get(:total)
    RUBY
    no.call("super inside a define_method block named eval", <<~RUBY, "total = 42", "sum", "local.reflective"),
      class Sandbox
        define_method(:eval) do |code|
          total = 42
          super(code)
        end
      end
      p Sandbox.new.eval("total")
    RUBY
    no.call("a TracePoint that reads another frame's local", <<~RUBY, "total = 42", "sum", "local.reflective"),
      got = []
      trace = TracePoint.new(:return) { |tp| got << tp.binding.local_variable_get(:total) }
      def work
        total = 42
        total
      end
      trace.enable { work }
      p got
    RUBY
    no.call("an alias of eval called from another scope", <<~RUBY, "total = 42", "sum", "local.reflective"),
      alias run_code eval
      def work
        total = 42
        run_code("total + 1")
      end
      p work
    RUBY
    no.call("eval taken as an unbound method", <<~RUBY, "total = 42", "sum", "local.reflective"),
      def work
        total = 42
        Kernel.instance_method(:eval).bind_call(self, "total + 1")
      end
      p work
    RUBY
    no.call("ERB evaluating in the top-level binding", <<~RUBY, "total = 42", "sum", "local.reflective"),
      require "erb"
      total = 42
      def render = ERB.new("<%= total %>").result
      puts render, total
    RUBY
    no.call("a handle on eval made in one scope and called in a nested block",
            <<~RUBY, "total = 42", "sum", "local.reflective"),
              ev = Kernel.method(:eval)
              [1].each do
                total = 42
                p ev.call("total")
              end
            RUBY
    no.call("an unbound eval held in a constant and bound in another def",
            <<~RUBY, "total = 42", "sum", "local.reflective"),
              EV = Kernel.instance_method(:eval)
              def work
                total = 42
                EV.bind_call(self, "total + 1")
              end
              p work
            RUBY
    no.call("a proc that calls super, given to define_method(:eval)", <<~RUBY, "total = 42", "sum", "local.reflective"),
      class Sandbox
        body = proc do |code|
          total = 42
          super(code)
        end
        define_method(:eval, &body)
      end
      p Sandbox.new.eval("total")
    RUBY
    no.call("Thread#add_trace_func reading another frame's local", <<~RUBY, "total = 42", "sum", "local.reflective"),
      got = []
      tracer = proc { |event, _file, _line, _id, frame, _klass| got << frame.local_variable_get(:total) if event == "return" && frame.local_variable_defined?(:total) }
      def work
        total = 42
        total
      end
      Thread.current.add_trace_func(tracer)
      work
      p got
    RUBY
    no.call("super_method of a def named eval", <<~RUBY, "total = 42", "sum", "local.reflective"),
      class Sandbox
        def eval(code)
          total = 42
          method(__method__).super_method.call(code)
        end
      end
      p Sandbox.new.eval("total")
    RUBY
    no.call("eval named by adjacent string literals", <<~RUBY, "total = 42", "sum", "local.reflective"),
      def work
        total = 42
        send("ev" "al", "total + 1")
      end
      p work
    RUBY
    no.call("Proc#binding reaching the frame the proc was made in", <<~RUBY, "total = 5", "sum", "local.reflective"),
      def make
        total = 5
        -> {}
      end
      p make.binding.local_variable_get(:total)
    RUBY
    no.call("a keyword parameter of a def", <<~RUBY, "k:", "v", "local.keyword-parameter"),
      def f(k:) = k
      p f(k: 1)
    RUBY
    no.call("an optional keyword parameter of a block", <<~RUBY, "k:", "v", "local.keyword-parameter"),
      show = proc { |k: 0| p k }
      show.call(k: 1)
    RUBY
    no.call("a named capture the match data is also read by", <<~'RUBY', "year,", "y", "local.named-capture"),
      if /(?<year>\d+)/ =~ "in 2026"
        p year, $~[:year]
      end
    RUBY
    no.call("a keyword as the new name", <<~RUBY, "x = 1", "class", "local.new-name-invalid"),
      x = 1
      p x
    RUBY
    no.call("a constant as the new name", <<~RUBY, "x = 1", "Total", "local.new-name-invalid"),
      def f
        x = 1
        x
      end
      p f
    RUBY
    no.call("a block parameter renamed to an outer local it uses", <<~RUBY, "n|", "total", "local.new-name-taken"),
      total = 10
      [1, 2].each { |n| total += n }
      p total
    RUBY
    no.call("an outer local renamed to a nested block's parameter", <<~RUBY, "total", "n", "local.new-name-taken"),
      total = 10
      [1, 2].each { |n| total += n }
      p total
    RUBY
    no.call("a local renamed to another local of its scope", <<~RUBY, "a = 1", "b", "local.new-name-taken"),
      a = 1
      b = 2
      p a + b * 10
    RUBY
    no.call("a block's own local renamed to an outer local", <<~RUBY, "t =", "seen", "local.new-name-taken"),
      seen = 0
      [1, 2].each { |n| t = n * 2; p t }
      p seen
    RUBY
    no.call("a new name the scope calls as a method", <<~RUBY, "x = ", "helper", "local.would-shadow-call"),
      def helper = "from the method"
      x = "local"
      puts helper
      puts x
    RUBY
    no.call("a new name defined? asks about as a method", <<~RUBY, "x = 2", "helper", "local.would-shadow-call"),
      def helper = 1
      x = 2
      p defined?(helper)
      p x
    RUBY
    no.call("a new name a nested block calls", <<~RUBY, "x)", "helper", "local.would-shadow-call"),
      def helper = 1
      def f(x) = [1].map { helper + x }
      def helper = 100
      p f(nil.to_a.size)
    RUBY
    no.call("two underscore parameters of one name", <<~RUBY, "_a,", "b", "local.rebinds")
      [[1, 2]].each { |_a, _a| puts _a }
    RUBY
  ]

  describe "an accepted rename" do
    accepted.each do |fixture|
      context "with #{fixture.label}" do
        let(:offset) { offset_of(fixture.source, fixture.anchor) }
        let(:plan) { described_class.new(fixture.source).rename(offset, fixture.new_name) }
        let(:old_name) do
          Rigor::Reflection::LocalBinding.at(Prism.parse(fixture.source.b).value, offset).name.to_s
        end

        it "leaves what Ruby prints unchanged (gate 3)" do
          expect(plan).to be_a(described_class::Plan)
          before = run_ruby(fixture.source)
          expect(before.last).to be(true)
          expect(plan.text).not_to eq(fixture.source.b)
          expect(run_ruby(plan.text)).to eq(before)
        end

        it "re-parses to the original tree with the name substituted (gate 4)" do
          original = Prism.parse(fixture.source.b).value
          edited = Prism.parse(plan.text)
          position = Rigor::Reflection::LocalBinding.index(original).index do |binding|
            binding.occurrences.any? { |occ| occ.start_offset <= offset && offset < occ.end_offset }
          end
          renamed = binding_shapes(original)
          renamed[position][0] = fixture.new_name.to_sym

          expect(edited.errors).to be_empty
          expect(node_classes(edited.value)).to eq(node_classes(original))
          expect(binding_shapes(edited.value)).to eq(renamed)
        end

        it "renames back to the original bytes, a shorthand staying expanded (gate 5)" do
          back = described_class.new(plan.text).rename(renamed_back_offset(plan), old_name)
          expect(back).to be_a(described_class::Plan)

          if plan.edits.none? { |edit| edit.start_offset == edit.end_offset }
            expect(back.text).to eq(fixture.source.b)
          else
            again = described_class.new(back.text).rename(renamed_back_offset(back), fixture.new_name)
            expect(again.text).to eq(plan.text)
            expect(run_ruby(back.text)).to eq(run_ruby(fixture.source))
          end
        end
      end
    end

    it "expands a shorthand once: n to m to n spells the pair out" do
      source = "x = 1\np({x:})\n"
      there = described_class.new(source).rename(0, "y")
      back = described_class.new(there.text).rename(0, "x")

      expect(there.text).to eq("y = 1\np({x: y})\n")
      expect(back.text).to eq("x = 1\np({x: x})\n")
    end
  end

  describe "local.warning-change" do
    def warnings(source)
      Dir.mktmpdir("rigor-local-rename-") do |dir|
        path = File.join(dir, "fixture.rb")
        File.binwrite(path, source)
        _out, err, status = RubyRun.capture("-w", path)
        [err.gsub(path, "fixture.rb"), status.success?]
      end
    end

    it "refuses to drop the underscore of a local nothing reads, which ruby -w would then warn about" do
      source = "def work\n  _unused = 1\n  2\nend\np work\n"
      offset = offset_of(source, "_unused")
      result = described_class.new(source).rename(offset, "unused")

      expect(result).to be_a(described_class::Refusal)
      expect(result.reasons.map(&:code)).to eq(["local.warning-change"])
      expect(warnings(source)).to eq(["", true])
      expect(warnings(unchecked_rename(source, offset, "unused")).first).to include("assigned but unused variable")
    end

    it "refuses to add the underscore to a local nothing reads, which ruby -w would then stop warning about" do
      source = "def work\n  unused = 1\n  2\nend\np work\n"
      offset = offset_of(source, "unused")
      result = described_class.new(source).rename(offset, "_unused")

      expect(result).to be_a(described_class::Refusal)
      expect(result.reasons.map(&:code)).to eq(["local.warning-change"])
      expect(warnings(source).first).to include("assigned but unused variable")
      expect(warnings(unchecked_rename(source, offset, "_unused"))).to eq(["", true])
    end

    it "offers both renames once the local is read, and a rename that keeps the underscore" do
      with = "def work\n  _used = 1\n  _used\nend\np work\n"
      without = "def work\n  used = 1\n  used\nend\np work\n"
      unread = "def work\n  _unused = 1\n  2\nend\np work\n"

      expect(described_class.new(with).rename(offset_of(with, "_used"), "used")).to be_a(described_class::Plan)
      expect(described_class.new(without).rename(offset_of(without, "used"), "_used"))
        .to be_a(described_class::Plan)
      expect(described_class.new(unread).rename(offset_of(unread, "_unused"), "_ignored"))
        .to be_a(described_class::Plan)
    end
  end

  describe "a refused rename" do
    refused.each do |fixture|
      context "with #{fixture.label}" do
        let(:offset) { offset_of(fixture.source, fixture.anchor) }

        it "refuses with #{fixture.code}, and Ruby shows the unchecked edit breaks the program" do
          result = described_class.new(fixture.source).rename(offset, fixture.new_name)
          expect(result).to be_a(described_class::Refusal)
          expect(result.reasons.map(&:code)).to include(fixture.code)

          before = run_ruby(fixture.source)
          expect(before.last).to be(true)
          expect(run_ruby(unchecked_rename(fixture.source, offset, fixture.new_name))).not_to eq(before)
        end
      end
    end
  end
end
