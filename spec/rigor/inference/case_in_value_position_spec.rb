# frozen_string_literal: true

require "spec_helper"

# Issue #4376 — a `case ... in` in value position answers no `nil` without an `else`, since an unmatched one raises
# `NoMatchingPatternError`. Its arms are typed under the enclosing scope, so the `nil` stays where a clause writes a
# local bound there.
RSpec.describe "a case/in in value position" do
  # Issue #4376 — the arm reads what the subject, the pattern or the arm changed, or the subject its class pattern
  # does not narrow there.
  stale_arms = {
    "a local the subject writes" => <<~BODY,
      def go(v)
        m = 1
        (case (m = v)
         in String then m
         end).upcase
      end
    BODY
    "a global a call in the subject writes" => <<~BODY,
      def go(v)
        $zz = 1
        (case gset(v)
         in Integer then $zz
         end).upcase
      end
      def gset(v) = ($zz = "s"; v)
    BODY
    "a local the subject's call mutates" => <<~BODY,
      def go(v)
        a = []
        if (case fill(a, v)
            in Integer then a.empty?
            end)
          1
        else 2 end
      end
      def fill(a, v) = (a << v if v > 1; v)
    BODY
    "a string the subject mutates" => <<~BODY,
      def go(v)
        s = +"a"
        if (case s.concat(v)
            in String then s == "a"
            end) then 1 else 2 end
      end
    BODY
    "a local a block in the subject writes" => <<~BODY,
      def go(v)
        x = 1
        (case v.tap { x = "s" }
         in Integer then x
         end).upcase
      end
    BODY
    "a local the subject's array writes" => <<~BODY,
      def go(v)
        x = 1
        (case [v, x = "s"]
         in [Integer, String] then x
         end).upcase
      end
    BODY
    "a compound write in the subject" => <<~BODY,
      def go(v)
        n = 0
        if (case (n += v)
            in Integer then n == 0
            end) then 1 else 2 end
      end
    BODY
    "an instance variable a call in the subject writes" => <<~BODY,
      def go(v)
        @ok = true
        if (case check(v)
            in Symbol then @ok
            end)
          1
        else
          2
        end
      end
      def check(v) = (@ok = false if v == :b; v)
    BODY
    "an instance variable read after a call" => <<~BODY,
      def go(v)
        @a = 1
        (case load_it(v)
         in Integer then @a
         end).upcase
      end
      def load_it(v) = (@a = "s"; v)
    BODY
    "a lambda pattern that writes" => <<~BODY,
      def go(v)
        @a = 1
        (case v
         in ->(x) { @a = "s"; true } then @a
         end).upcase
      end
    BODY
    "a call in the arm's array" => <<~BODY,
      def go(v)
        @a = 1
        (case v
         in Integer then [set_it, @a].last
         end).upcase
      end
      def set_it = @a = "s"
    BODY
    "a validity flag" => <<~BODY,
      def go(v)
        @valid = true
        return 1 if (case validate(v)
                     in Integer then @valid
                     end)
        2
      end
      def validate(v)
        @valid = false if v < 0
        v
      end
    BODY
    "an array the subject's call fills" => <<~BODY,
      def go(v)
        errors = []
        return 1 if (case parse(v, errors)
                     in Integer then errors.empty?
                     end)
        2
      end
      def parse(v, errors)
        errors << "neg" if v < 0
        v
      end
    BODY
    "a declared `Numeric` under `in Integer`" => <<~BODY,
      def go(v)
        (case v
         in Integer then v
         end).succ
      end
    BODY
    "a declared `StandardError` under `in KeyError`" => <<~BODY,
      def go(v)
        (case v
         in KeyError then v
         end).key.to_s
      end
    BODY
    "a rescued error under `in KeyError`" => <<~BODY,
      def go(v)
        {}.fetch(v)
      rescue StandardError => e
        (case e
         in KeyError then e
         end).key.to_s
      end
    BODY
    "a rescued error as an array element" => <<~BODY,
      def go(v)
        {}.fetch(v)
      rescue StandardError => e
        [case e
         in KeyError then e
         end].first.receiver.size
      end
    BODY
    "a declared `Object` under a hash pattern" => <<~BODY
      def go(v)
        (case v
         in {name: String} then v
         end)[:name].upcase
      end
    BODY
  }

  def calls_in(node, found = [])
    found << node if node.is_a?(Prism::CallNode)
    node.compact_child_nodes.each { |child| calls_in(child, found) }
    found
  end

  # The described type of the argument of the one `probe(…)` call in `body`, inside `def t(v)`.
  def probed(body)
    program = Prism.parse("def t(v)\n#{body}\nend\n").value
    index = Rigor::Inference::ScopeIndexer.index(program, default_scope: Rigor::Scope.empty)
    call = calls_in(program).find { |node| node.name == :probe }
    index[call].type_of(call.arguments.arguments.first).describe
  end

  def diagnostics(source, signature_paths: nil)
    settings = { "paths" => [], "signature_paths" => signature_paths }.compact
    runner = Rigor::Analysis::Runner.new(configuration: Rigor::Configuration.new(settings), cache_store: nil)
    result = guarded_run_source(runner, source: source, path: "mem.rb")
    result.diagnostics.select { |d| d.path == "mem.rb" }.map(&:message)
  end

  describe "the type of the value" do
    it "is the union of the arms as an argument" do
      expect(probed("probe(case v\n  in 9 then 2\n  in Integer then 0\n  end)")).to eq("0 | 2")
    end

    it "is the union of the arms as an array element" do
      expect(probed("probe([case v\n  in Integer then 4\n  end])")).to eq("[4]")
    end

    it "is the union of the arms as an operand" do
      expect(probed("probe(!(case v\n  in Integer then true\n  end))")).to eq("false")
    end

    # The two `nil` examples are guards: each answers the same with and without the fix.
    it "keeps the `nil` of an empty `else`" do
      expect(probed("probe(case v\n  in Integer then 4\n  else\n  end)")).to eq("4?")
    end

    it "keeps the `nil` of an unmatched `case/when`" do
      expect(probed("probe(case v\n  when Integer then 4\n  end)")).to eq("4?")
    end

    it "drops the `nil` where a pattern captures a name that is not bound outside" do
      expect(probed("probe(case v\n  in String => s then 4\n  end)")).to eq("4")
    end

    it "keeps the `nil` where a pattern captures a name bound outside" do
      expect(probed("x = 1\nprobe(case v\n  in String => x then x\n  end)")).to eq("1?")
    end

    it "drops the `nil` over arms that are one plain expression each" do
      expect(probed("probe(case v\n  in 1 then [1.abs, \"a\#{2}\"]\n  end)")).to eq("[1, String]")
      expect(probed("probe(case v\n  in String => s then s.size\n  in Integer then 3 || 4\n  end)"))
        .not_to end_with("?")
    end

    # Each of these can leave a stale reading behind the arm's value.
    it "keeps the `nil` where a clause holds anything that is not a plain expression" do
      ["in 2 then 1\n    2", "in 2 then (v.clear\n    1)", "in 2 then [1].each { 1 }", "in 2 then @a ||= 1",
       "in 2 if v.odd? then 1", "in 2 then v", "in 2 then v.to_s", "in 2 then [v, 1]", "in 2 then \"s\#{v}\"",
       "in 2 then self", "in 2 then @a", "in 2 then @@a", "in 2 then $a", "in 2 then A", "in 2 then A.size",
       "in 2 then now", "in 2 then $1", "in 2 then $~", "in 2 then yield", "in 2 then super"].each do |clause|
        expect(probed("probe(case v\n  #{clause}\n  end)")).to end_with("?").or(end_with("nil")), clause
      end
    end
  end

  describe "diagnostics" do
    it "reports no return type mismatch for the last expression of a method" do
      source = <<~RUBY
        class X
          def go(v)
            case v
            in 9 then 2
            in Integer then 0
            end
          end
        end
        X.new.go(1) #=> 0
        X.new.go(9) #=> 2
      RUBY
      sig = RunnerHelpers.materialise_sig("x.rbs" => "class X\n  def go: (Integer) -> Integer\nend\n")

      expect(diagnostics(source, signature_paths: [sig])).to eq([])
    end

    # A guard: without the `nil` this would report `upcase` for the outer `1`.
    it "reports nothing for a method call on an arm that rebinds an outer name" do
      source = <<~RUBY
        def a(v) # a("a") #=> "A"
          x = 1
          (case v
           in String => x then x
           end).upcase
        end
      RUBY

      expect(diagnostics(source)).to eq([])
    end

    # Guards: each is silent with and without the fix. Evaluating the arms with their captures reports both.
    it "reports nothing on a capture over a Range pattern" do
      source = <<~RUBY
        def a(v) # a(200) #=> 201
          (case v
           in 200..299 => code then code
           end) + 1
        end
      RUBY

      expect(diagnostics(source)).to eq([])
    end

    it "reports nothing on a capture after an `in nil` arm" do
      source = <<~RUBY
        def a(f) # a(true) #=> "A"
          k = f ? "a" : nil
          r = [case k
               in nil then raise ArgumentError
               in s then s
               end].first
          r.upcase
        end
      RUBY

      expect(diagnostics(source)).to eq([])
    end

    stale_arms.each do |label, body|
      it "reports nothing on #{label}" do
        sig = RunnerHelpers.materialise_sig("a.rbs" => <<~RBS)
          class Numbers
            def go: (Numeric) -> untyped
          end
          class Errors
            def go: (StandardError) -> untyped
          end
          class Named
            def go: (Object) -> untyped
          end
        RBS
        name = { "a declared `Numeric` under `in Integer`" => "Numbers",
                 "a declared `StandardError` under `in KeyError`" => "Errors",
                 "a declared `Object` under a hash pattern" => "Named" }.fetch(label, "Arms")

        found = diagnostics("class #{name}\n#{body}end\n", signature_paths: [sig])

        expect(found.grep_v(/previously assigned/)).to eq([])
      end
    end

    it "still reports an undefined method on the value (positive control)" do
      source = "def a(v) = (case v\n  in Integer then 4\n  end).no_such_method\n"

      expect(diagnostics(source)).to contain_exactly(a_string_including("undefined method `no_such_method'"))
    end
  end
end
