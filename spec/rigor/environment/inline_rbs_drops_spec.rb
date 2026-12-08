# frozen_string_literal: true

require "rigor/environment/inline_rbs_drops"

# Issue #3811 — which virtual (inline-RBS) sources the loader dropped, and why. The derivation reads the built
# environment's buffers and the loader's inputs, so a cache HIT derives the same drops a cold build did.
RSpec.describe Rigor::Environment::InlineRbsDrops do
  let(:unparseable) { ["virtual:rbs-inline:/app/lib/broken.rb", "class SS < Struct[]\nend\n"] }
  let(:collider) { ["virtual:rbs-inline:/app/lib/m.rb", "module M\n  Item: untyped\nend\n"] }
  let(:clean) { ["virtual:rbs-inline:/app/lib/ok.rb", "module Ok\nend\n"] }
  let(:not_utf8) { ["virtual:rbs-inline:/app/lib/bytes.rb", "module B\n# caf\xE9\nend\n".b.force_encoding("UTF-8")] }

  def built_with(*names)
    buffer = Struct.new(:name)
    Struct.new(:buffers).new(names.map { |name| buffer.new(name) })
  end

  describe ".derive" do
    it "reports a text that does not parse as unparseable, with the RBS error's first line" do
      rows = described_class.derive(built_with(clean.first), [unparseable, clean])

      expect(rows.size).to eq(1)
      name, reason, detail = rows.first
      expect([name, reason]).to eq([unparseable.first, described_class::UNPARSEABLE])
      expect(detail).to include("Syntax error")
      expect(detail).not_to include("\n")
    end

    it "reports a parseable text absent from the environment as a collision, with no detail" do
      expect(described_class.derive(built_with(clean.first), [collider, clean]))
        .to eq([[collider.first, described_class::COLLISION, nil]])
    end

    it "reports nothing for a text the environment holds, parseable or not" do
      expect(described_class.derive(built_with(collider.first, unparseable.first), [collider, unparseable])).to be_empty
    end

    it "reports nothing for an empty text" do
      empty = ["virtual:rbs-inline:/app/lib/empty.rb", ""]
      expect(described_class.derive(built_with, [empty])).to be_empty
    end

    it "refuses invalid UTF-8 before the parser sees it, as unparseable" do
      rows = described_class.derive(built_with, [not_utf8])
      expect(rows).to eq([[not_utf8.first, described_class::UNPARSEABLE, "the text is not valid UTF-8"]])
    end

    it "with no built environment, names the unparseable drops and cannot name a collision" do
      rows = described_class.derive(nil, [unparseable, collider])
      expect(rows.map(&:first)).to eq([unparseable.first])
      expect(rows.first[1]).to eq(described_class::UNPARSEABLE)
    end

    it "returns the rows sorted by name, whatever order the inputs arrive in" do
      rows = described_class.derive(built_with, [collider, unparseable])
      expect(rows.map(&:first)).to eq(rows.map(&:first).sort)
    end

    it "is frozen" do
      expect(described_class.derive(built_with, [unparseable])).to be_frozen
    end
  end

  describe ".line_for" do
    it "names the file and the RBS error for an unparseable source" do
      line = described_class.line_for("virtual:rbs-inline:/app/lib/s.rb", described_class::UNPARSEABLE, "Syntax error")
      expect(line).to eq("/app/lib/s.rb: the RBS rendered from its annotations does not parse: Syntax error")
    end

    it "names the file and the collision for a source another declaration already covers" do
      line = described_class.line_for("virtual:rbs-inline:/app/lib/m.rb", described_class::COLLISION, nil)
      expect(line).to eq("/app/lib/m.rb: declares a name another signature source already declares")
    end
  end

  describe ".source_path" do
    it "returns the source file a virtual buffer name was rendered from" do
      expect(described_class.source_path("virtual:rbs-inline:/app/lib/m.rb")).to eq("/app/lib/m.rb")
    end

    it "keeps colons that belong to the path" do
      expect(described_class.source_path("virtual:rbs-inline:C:/app/m.rb")).to eq("C:/app/m.rb")
    end
  end

  describe ".describe" do
    let(:rows) { (1..7).map { |i| ["virtual:rbs-inline:/app/lib/f#{i}.rb", described_class::COLLISION, nil] } }

    it "bounds the list and counts the rest" do
      text = described_class.describe(rows, limit: 5)
      expect(text.lines.size).to eq(6)
      expect(text).to include("… and 2 more")
    end

    it "lists every row when the count is within the limit" do
      expect(described_class.describe(rows.first(2), limit: 5).lines.size).to eq(2)
    end
  end
end
