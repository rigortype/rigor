# frozen_string_literal: true

require "spec_helper"

# Issue #4376 — a `case ... in` in value position answers no `nil` without an `else`, since an unmatched one raises
# `NoMatchingPatternError`. Its arms are typed under the enclosing scope, so the `nil` stays where a clause writes a
# local bound there.
RSpec.describe "a case/in in value position" do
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
      expect(probed("probe(case v\n  in Integer then v.to_s\n  in Symbol then \"s\#{v}\"\n  in nil\n  end)"))
        .not_to end_with("| nil?")
      expect(probed("probe(case v\n  in Integer then [v.abs, 1].size\n  in Symbol then 3 || 4\n  end)"))
        .to eq("2 | 3")
    end

    # Each of these can leave a narrowed binding stale when the arm's value is read.
    it "keeps the `nil` where a clause holds more than one plain expression" do
      ["in 2 then @a = \"s\"\n    1", "in 2 then (v.clear\n    1)", "in 2 then v.each { 1 }\n    1",
       "in 2 then @a ||= 1", "in 2 if v.odd? then 1"].each do |clause|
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

    it "still reports an undefined method on the value (positive control)" do
      source = "def a(v) = (case v\n  in Integer then 4\n  end).no_such_method\n"

      expect(diagnostics(source)).to contain_exactly(a_string_including("undefined method `no_such_method'"))
    end
  end
end
