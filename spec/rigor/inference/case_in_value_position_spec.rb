# frozen_string_literal: true

require "spec_helper"

# Issue #4376 — a `case ... in` in value position reads as the statement form does: no `nil` without an `else`, since an
# unmatched one raises `NoMatchingPatternError`, and each arm typed with the names its pattern binds.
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

    it "types an arm with the name its pattern binds, not the outer one" do
      expect(probed("x = 1\nprobe(case v\n  in String => x then x\n  end)")).to eq("String")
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

    # A guard: with the old `nil` in the union this read `1 | nil` and was silent, and dropping only the `nil` would
    # report `upcase` for 1.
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

    it "still reports an undefined method on the value (positive control)" do
      source = "def a(v) = (case v\n  in Integer then 4\n  end).no_such_method\n"

      expect(diagnostics(source)).to contain_exactly(a_string_including("undefined method `no_such_method'"))
    end
  end
end
