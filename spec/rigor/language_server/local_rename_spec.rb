# frozen_string_literal: true

require "rigor/language_server"

# Issue #3565 (#2730 R1, ADR-136) — the local rename table of `docs/internal-spec/language-server.md` § "Rename".
# The Ruby witnesses (gates 3 to 5, and each refusal's break) are `spec/integration/local_rename_witness_spec.rb`.
RSpec.describe Rigor::LanguageServer::LocalRename do
  def at(source, anchor) = source.b.index(anchor.b)

  def codes(result)
    expect(result).to be_a(described_class::Refusal)
    result.reasons.map(&:code)
  end

  def rename(source, anchor, new_name) = described_class.new(source).rename(at(source, anchor), new_name)

  describe "#prepare" do
    it "answers the name under the cursor and its byte range" do
      source = "value = 1\nputs value\n"

      expect(described_class.new(source).prepare(16)).to eq(
        described_class::Target.new(name: "value", start_offset: 15, end_offset: 20)
      )
    end

    it "counts a cursor right after the name as on it" do
      expect(described_class.new("ab = 1\n").prepare(2)).to have_attributes(start_offset: 0, end_offset: 2)
    end

    it "answers nil where no local and no method name is" do
      source = "X = 1\n@a = :sym\n"

      expect(described_class.new(source).prepare(0)).to be_nil
      expect(described_class.new(source).prepare(at(source, "sym"))).to be_nil
      expect(described_class.new(source).rename(0, "y")).to be_nil
    end

    it "refuses a method name with target.method, at a call and at a def" do
      source = "def run(a) = a\nrun(1)\n"

      expect(codes(described_class.new(source).prepare(at(source, "run(a)")))).to eq(["target.method"])
      expect(codes(described_class.new(source).prepare(at(source, "run(1)")))).to eq(["target.method"])
      expect(codes(described_class.new(source).rename(at(source, "run(1)"), "go"))).to eq(["target.method"])
    end

    it "refuses a buffer with a syntax error" do
      expect(codes(described_class.new("x = (1\n").prepare(0))).to eq(["local.unparsed"])
    end

    it "refuses the implicit it and a numbered parameter" do
      source = "[1].each { p it }\n[1].each { p _1 }\n"

      expect(codes(described_class.new(source).prepare(at(source, "it")))).to eq(["local.implicit"])
      expect(codes(described_class.new(source).prepare(at(source, "_1")))).to eq(["local.implicit"])
    end

    it "renames a local named it" do
      expect(rename("it = 1\np it\n", "it", "x").text).to eq("x = 1\np x\n")
    end

    it "refuses the anonymous parameters and ..." do
      source = "def a(*, **, &) = b(*, **, &)\ndef c(...) = b(...)\n"

      ["*, ", "**, ", "&) =", "...) ="].each do |anchor|
        expect(codes(described_class.new(source).prepare(at(source, anchor)))).to eq(["local.anonymous-parameter"])
      end
    end

    it "names the keyword parameter's declaration as the site" do
      source = "def f(key: 1) = key\n"
      refusal = described_class.new(source).prepare(at(source, "key\n"))

      expect(refusal.reasons.map { |reason| [reason.code, reason.sites] })
        .to eq([["local.keyword-parameter", [[6, 9]]]])
    end

    it "refuses a named-capture local from any of its occurrences" do
      source = "if /(?<year>[0-9]+)/ =~ s\n  p year\nend\n"

      expect(codes(described_class.new(source).prepare(at(source, "year\n")))).to eq(["local.named-capture"])
    end

    it "does not refuse a local beside a named capture of another name" do
      source = "s = '1'\nif /(?<year>[0-9]+)/ =~ s\n  p year\nend\n"

      expect(described_class.new(source).prepare(0)).to be_a(described_class::Target)
    end
  end

  describe "local.reflective" do
    it "names the reflective call as the site" do
      source = "x = 1\nbinding.irb\n"
      refusal = described_class.new(source).prepare(0)

      expect(refusal.reasons.map { |reason| [reason.code, reason.sites] }).to eq([["local.reflective", [[6, 13]]]])
    end

    it "does not refuse for a reflective call in a nested def, or in the scope around a block's own local" do
      nested = "x = 1\ndef f = binding\np x\n"
      around = "p binding\n[1].each { |n| p n }\n"

      expect(described_class.new(nested).prepare(0)).to be_a(described_class::Target)
      expect(described_class.new(around).prepare(at(around, "n|"))).to be_a(described_class::Target)
    end

    it "refuses a block's local when the block calls eval" do
      source = "[1].each { |n| eval('n') }\n"

      expect(codes(described_class.new(source).prepare(at(source, "n|")))).to eq(["local.reflective"])
    end
  end

  describe "the new name" do
    %w[class nil self true __FILE__ Foo x? x= @x $x 1x _1 it a-b].each do |name|
      it "refuses #{name.inspect} as not a local's name" do
        expect(codes(rename("x = 1\n", "x", name))).to eq(["local.new-name-invalid"])
      end
    end

    it "refuses an empty name, a name with a space or a newline, and invalid bytes" do
      ["", "a b", "a\n", "a\nb = 1", "\xFF".b, nil].each do |name|
        expect(codes(rename("x = 1\n", "x", name))).to eq(["local.new-name-invalid"])
      end
    end

    # Each parses as one local-variable write, of a name that is not the whole text.
    it "refuses text the parser reads a shorter name from" do
      ["x ", " x", "a=b", "x#", "x;"].each do |name|
        expect(codes(rename("x = 1\n", "x", name))).to eq(["local.new-name-invalid"])
      end
    end

    it "accepts a multibyte name and an underscore" do
      expect(rename("x = 1\n", "x", "名前").text).to eq("名前 = 1\n".b)
      expect(rename("x = 1\np x\n", "x", "_").text).to eq("_ = 1\np _\n")
    end

    it "answers no edits when the new name is the current name" do
      expect(rename("x = 1\n", "x", "x")).to eq(described_class::Plan.new(edits: [], text: "x = 1\n"))
    end

    it "refuses a local of the same scope, naming its declaration" do
      refusal = rename("a = 1\nb = 2\n", "a", "b")

      expect(refusal.reasons.map { |reason| [reason.code, reason.sites] }).to eq([["local.new-name-taken", [[6, 7]]]])
    end

    it "refuses a parameter of the same def" do
      expect(codes(rename("def f(a, b) = a\n", "a,", "b"))).to eq(["local.new-name-taken"])
    end

    it "offers a name another def, or a sibling block, already uses" do
      expect(rename("def f(a) = a\ndef g(b) = b\n", "b)", "a")).to be_a(described_class::Plan)
      expect(rename("f { |a| a }\ng { |b| b }\n", "b|", "a")).to be_a(described_class::Plan)
    end

    it "refuses a name the scope calls without a receiver, naming the call" do
      refusal = rename("x = 1\nputs x\nhelper\nself.helper\n", "x", "helper")

      expect(refusal.reasons.map { |reason| [reason.code, reason.sites] })
        .to eq([["local.would-shadow-call", [[13, 19]]]])
    end

    it "does not name a local outside the def as taken" do
      source = "helper = 1\ndef b\n  x = 1\n  helper\nend\n"

      expect(codes(rename(source, "x", "helper"))).to eq(["local.would-shadow-call"])
    end

    it "offers a name that is only called with a receiver, as a symbol or as a label" do
      expect(rename("x = 1\nself.helper\nfoo.helper(helper: :helper)\n", "x", "helper"))
        .to be_a(described_class::Plan)
    end
  end

  describe "the edit" do
    it "replaces name tokens only, in source order" do
      plan = rename("x = 1\nx += 2\n", "x", "sum")

      expect(plan.edits).to eq([described_class::Edit.new(start_offset: 0, end_offset: 1, text: "sum"),
                                described_class::Edit.new(start_offset: 6, end_offset: 7, text: "sum")])
      expect(plan.text).to eq("sum = 1\nsum += 2\n")
    end

    it "expands a shorthand pair by inserting the value after the key" do
      plan = rename("x = 1\nf(x:)\n", "x", "y")

      expect(plan.edits.last).to eq(described_class::Edit.new(start_offset: 10, end_offset: 10, text: " y"))
      expect(plan.text).to eq("y = 1\nf(x: y)\n")
    end

    it "refuses with local.rebinds when the edited buffer does not parse" do
      expect(codes(rename("f { |_a, _a| _a }\n", "_a", "b"))).to eq(["local.rebinds"])
    end

    it "refuses with local.unclassified when Prism resolves a spelling the binding walk did not list" do
      source = "x = 1\np x\n"
      allow(Rigor::Reflection::LocalBinding).to receive(:at).and_wrap_original do |original, root, offset|
        binding = original.call(root, offset)
        Rigor::Reflection::LocalBinding.new(name: binding.name, scope_node: binding.scope_node)
                                       .tap { |partial| partial.add(binding.occurrences.first) }
      end

      refusal = described_class.new(source).rename(0, "y")

      expect(refusal.reasons.map { |reason| [reason.code, reason.sites] }).to eq([["local.unclassified", [[8, 9]]]])
    end
  end

  describe Rigor::LanguageServer::LocalRename::Isomorphism do
    def same?(original, edited, new_name)
      root = Prism.parse(original).value
      binding = Rigor::Reflection::LocalBinding.at(root, 0)
      described_class.new(binding, new_name).same?(root, Prism.parse(edited).value)
    end

    it "holds for the name substituted at the occurrences, a shorthand expanded" do
      expect(same?("x = 1\nf(x:)\np x\n", "y = 1\nf(x: y)\np y\n", :y)).to be(true)
    end

    it "fails when a shorthand of another name was expanded" do
      expect(same?("x = 1\ny = 2\nf(y:)\n", "z = 1\ny = 2\nf(y: y)\n", :z)).to be(false)
    end

    it "fails when a shorthand of the local was left as it was" do
      expect(same?("x = 1\nf(x:)\n", "y = 1\nf(x:)\n", :y)).to be(false)
    end

    it "fails when a call became a local read" do
      expect(same?("x = 1\nhelper\n", "helper = 1\nhelper\n", :helper)).to be(false)
    end

    it "fails when a name that is not the local's changed" do
      expect(same?("x = 1\nfoo(x)\n", "y = 1\nbar(y)\n", :y)).to be(false)
    end

    it "fails when a node of the same fields changed its class" do
      expect(same?("x = true\n", "y = false\n", :y)).to be(false)
      expect(same?("x = 1\nx ||= 2\n", "y = 1\ny &&= 2\n", :y)).to be(false)
    end

    it "fails when an occurrence kept its old name" do
      expect(same?("x = 1\nx = 2\n", "z = 1\nx = 2\n", :z)).to be(false)
    end

    it "fails when a depth changed" do
      expect(same?("x = 1\nf { y = 2 }\n", "y = 1\nf { y = 2 }\n", :y)).to be(false)
    end

    it "fails when a literal changed" do
      expect(same?("x = 1\n", "y = 2\n", :y)).to be(false)
    end
  end

  # ADR-136 WD6, the local twin of node-kind closure: a Prism release that adds a node resolving a local, or a node
  # opening a local scope, fails here until the tables classify it.
  describe "closure over Prism's node kinds" do
    def node_classes_with(field_name)
      Prism.constants.map { |name| Prism.const_get(name) }
           .select { |const| const.is_a?(Class) && const < Prism::Node }
           .select { |node| Prism::Reflection.fields_for(node).any? { |field| field.name == field_name } }
    end

    it "classifies every node with a depth" do
      expect(node_classes_with(:depth)).to match_array(described_class::Tree::DEPTH_NODES)
    end

    it "classifies every node with a locals table as a scope or as not one" do
      expect(node_classes_with(:locals))
        .to match_array(described_class::Tree::SCOPE_OUTER_FIELDS.keys + described_class::Tree::NOT_A_SCOPE)
    end

    it "lists the binding walk's occurrence nodes: every one has a depth or declares in its own scope" do
      source = <<~RUBY
        def f(a, b = 1, *c, d:, e: 2, **g, &h)
          i = 1
          i += 1
          i ||= 2
          i &&= 3
          j, k = 1
          [1].each { |l; m| p l, m, i }
        end
      RUBY
      nodes = Rigor::Reflection::LocalBinding.index(Prism.parse(source).value)
                                             .flat_map { |binding| binding.occurrences.map { |occ| occ.node.class } }

      expect(nodes.uniq - described_class::Tree::DEPTH_NODES - described_class::Tree::DECLARING_NODES).to be_empty
    end
  end
end
