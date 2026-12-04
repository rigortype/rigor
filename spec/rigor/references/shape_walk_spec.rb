# frozen_string_literal: true

require "rigor/references/boundary_scan"
require "rigor/references/shape_walk"

# Issue #3566 (ADR-136 WD1 tier 1) — the shape and the syntax-decided verdict of each spelling of a name.
RSpec.describe Rigor::References::ShapeWalk do
  # [token, shape, verdict, reason] for every claim, in source order.
  def claims(source, name = :label)
    walk = described_class.new(source, name: name, stem: Rigor::References::BoundaryScan.stem(name))
    (walk.claims + walk.super_claims).sort_by { |claim| claim.range.begin }.map do |claim|
      [source.b.byteslice(claim.range.begin, claim.range.size), claim.shape, claim.verdict, claim.reason]
    end
  end

  def claim(source, name = :label)
    found = claims(source, name)
    raise "expected one claim, got #{found.inspect}" unless found.size == 1

    found.first
  end

  describe "definitions and calls, which tier 2 types" do
    it "leaves the verdict of a def, a call and a safe-navigation call open" do
      expect(claims("def label = 1\nlabel\nitem&.label\n")).to eq(
        [["label", :def, nil, nil], ["label", :call, nil, nil], ["label", :call, nil, nil]]
      )
    end

    it "reads an attribute write as the writer, and a compound write as both names" do
      expect(claims("item.label = 1\nitem.label ||= 2\n", :label=)).to eq(
        [["label", :attr_write, nil, nil], ["label", :compound_write, nil, nil]]
      )
    end

    it "reads a multiple-assignment target as a call target" do
      expect(claims("item.label, b = 1, 2\n", :label=).first).to eq(["label", :call_target, nil, nil])
    end

    it "reads a name with another suffix as another name" do
      expect(claims("def label? = 1\nitem.label = 2\nlabel!\n")).to eq(
        [["label?", :def, :other_name, nil], ["label", :attr_write, :other_name, nil],
         ["label!", :call, :other_name, nil]]
      )
    end

    it "emits a `super` row at the keyword inside a def of the name, and none inside another def" do
      expect(claims("def label = super.upcase\ndef other = super\n")).to eq(
        [["label", :def, nil, nil], ["super", :super, nil, nil]]
      )
    end

    it "emits a `super` row for a zsuper" do
      expect(claims("def label\n  super\nend\n").last).to eq(["super", :super, nil, nil])
    end
  end

  describe "other names sharing the stem" do
    it "reads locals, parameters and the three variable sigils as other names" do
      source = "def m(label, *rest, label2: 1)\n  label = 1\n  @label = @@label = $label = label\nend\n"

      expect(claims(source).map { |token, shape, verdict, _| [token, shape, verdict] }).to eq(
        [["label", :local, :other_name], ["label", :local, :other_name], ["@label", :ivar, :other_name],
         ["@@label", :cvar, :other_name], ["$label", :gvar, :other_name], ["label", :local, :other_name]]
      )
    end

    it "reads a keyword parameter, sigil-less `$-` globals and constants as other names" do
      expect(claims("def m(label:) = 1\n", :label)).to eq([["label:", :local, :other_name, nil]])
      expect(claims("$-i = 1\n", :i)).to eq([["$-i", :gvar, :other_name, nil]])
      expect(claims("Label = A::Label\n", :Label).map { |_, shape, verdict, _| [shape, verdict] })
        .to eq([%i[constant other_name], %i[constant other_name]])
    end
  end

  describe "symbols" do
    it "refuses a symbol, a label and a `%i[]` element as `mention.symbol`" do
      expect(claims("send(:label)\nh = { label: 1 }\n%i[label]\n").map { |_, shape, _, reason| [shape, reason] }).to eq(
        [[:symbol, "mention.symbol"], [:label, "mention.symbol"], [:symbol, "mention.symbol"]]
      )
    end

    it "refuses `&:name` as `mention.to-proc`" do
      expect(claim("items.map(&:label)\n")).to eq(["label", :to_proc, :unresolved, "mention.to-proc"])
    end

    it "claims a `{label:}` shorthand once, from its key" do
      expect(claims("label = 1\nh = { label: }\n").last).to eq(["label", :shorthand, :unresolved, "mention.symbol"])
    end

    it "refuses a word inside an interpolated symbol as a name the skeleton constructs" do
      expect(claim(":\"label_\#{x}\"\n", :label_)).to eq(["label_", :symbol, :unresolved, "pattern.constructs-name"])
    end
  end

  describe "strings, regexps and command strings" do
    it "refuses a string whose whole value is the name, and keeps a sibling name apart" do
      expect(claims("a = \"label\"\nb = 'label?'\n")).to eq(
        [["label", :string, :unresolved, "mention.string"], ["label?", :string, :other_name, nil]]
      )
    end

    it "refuses a word after `.`, `#` or `:` in a string and leaves prose inert" do
      expect(claims("x = \"call .label, #label, :label; the label\"\n").map { |_, shape, verdict, _| [shape, verdict] })
        .to eq(([%i[string unresolved]] * 3) + [%i[string_word inert]])
    end

    it "refuses every word of a string a string evaluator compiles" do
      expect(claims("instance_eval(\"label + 1\")\nERB.new(\"<%= label %>\")\n").map(&:last))
        .to eq(["mention.string-eval"] * 2)
    end

    it "reads an evaluator reached through a sender, a handle or a computed name as one, and another call as not" do
      source = "send(:instance_eval, \"label\")\nmethod(:eval).call(\"label\")\nsend(name, \"label\")\n" \
               "send(:puts, \"the label\")\n"

      expect(claims(source).map { |_, shape, _, _| shape }).to eq(%i[string_eval string_eval string_eval string_word])
    end

    it "refuses the words of an interpolated string a string evaluator compiles" do
      expect(claim("eval(\"label + \#{x}\")\n").last).to eq("mention.string-eval")
    end

    it "leaves regexp and command-string words inert" do
      expect(claims("/label/\n`label`\n").map { |_, shape, verdict, _| [shape, verdict] })
        .to eq([%i[regexp_word inert], %i[xstring_word inert]])
    end

    it "reads a heredoc's tag as syntax and its body as a string" do
      expect(claims("x = <<~LABEL\n  the label\nLABEL\n", :LABEL).map do |_, shape, _, _|
        shape
      end).to eq(%i[syntax syntax])
      expect(claim("x = <<~T\n  the label\nT\n")).to eq(["label", :string_word, :inert, nil])
    end
  end

  describe "comments and syntax" do
    it "refuses a code-shaped comment word and leaves prose inert" do
      expect(claims("# the label\n# call .label or label() or #label\n#label\n").map { |_, _, verdict, _| verdict })
        .to eq(%i[inert unresolved unresolved unresolved inert])
    end

    it "reads every rbs-inline declaration form as an `:rbs_comment` row for tier 2" do
      source = <<~RUBY
        #: () -> label
        def a = 1
        # @rbs label: Integer
        # @rbs return: label
        def b(label) = 1
        # @rbs! def label: () -> Integer
        # @rbs!
        #   def label: () -> Integer
        #   def other: (label) -> void
        # the label, prose again
      RUBY
      rows = claims(source).reject { |_, shape, _, _| shape == :local }.map { |_, shape, verdict, _| [shape, verdict] }

      expect(rows).to eq(([[:rbs_comment, nil]] * 6) + [%i[comment inert]])
    end

    it "keeps a tab-indented `@rbs!` block open past its opener" do
      source = "#\t@rbs!\n#\t\tdef label: () -> Integer\n#\tthe label\n"

      expect(claims(source).map { |_, shape, _, _| shape }).to eq(%i[rbs_comment comment])
    end

    it "reads keywords and delimiters as inert syntax" do
      source = "if x then 1 end\nnil\n%w[a]\n"

      expect([claim(source, :then), claim(source, :nil?), claim(source, :end), claim(source, :w)].map { |c| c[1..2] })
        .to all(eq(%i[syntax inert]))
    end

    it "refuses a word after `__END__`, which `DATA` reads" do
      expect(claim("x = 1\n__END__\nlabel\n")).to eq(["label", :data, :unresolved, "mention.unparsed"])
    end
  end

  it "reports a file Prism cannot parse, and claims nothing in it" do
    walk = described_class.new("def label(\n", name: :label, stem: "label")

    expect([walk.unparsed?, walk.claims]).to eq([true, []])
  end
end
