# frozen_string_literal: true

require "rigor/environment/inline_rbs_drops"

# Issue #3811 — which virtual (inline-RBS) sources the loader dropped, and why. A collision is reported only when the
# dropped source loses a declaration the environment built without it no longer carries. The examples build real RBS
# environments, because the derivation reads their class, constant and buffer tables.
RSpec.describe Rigor::Environment::InlineRbsDrops do
  let(:unparseable) { ["virtual:rbs-inline:/app/lib/broken.rb", "class SS < Struct[]\nend\n"] }
  let(:not_utf8) { ["virtual:rbs-inline:/app/lib/bytes.rb", "module B\n# caf\xE9\nend\n".b.force_encoding("UTF-8")] }
  let(:clean) { ["virtual:rbs-inline:/app/lib/ok.rb", "module Ok\nend\n"] }

  # `sources` is `[[buffer_name, rbs_text], ...]`: the signature sources the environment was built from.
  def env_with(*sources)
    RBS::Environment.new.tap do |env|
      sources.each do |name, text|
        buffer = RBS::Buffer.new(name: name, content: text)
        _buffer, directives, decls = RBS::Parser.parse_signature(buffer)
        env.add_source(RBS::Source::RBS.new(buffer, directives, decls))
      end
    end
  end

  def derive(env, *virtuals)
    described_class.derive(env, virtuals)
  end

  describe ".derive" do
    it "reports a text that does not parse as unparseable, with the RBS error's first line" do
      rows = derive(env_with(clean), unparseable)

      expect(rows.size).to eq(1)
      name, reason, detail = rows.first
      expect([name, reason]).to eq([unparseable.first, described_class::UNPARSEABLE])
      expect(detail).to include("Syntax error")
      expect(detail).not_to include("\n")
    end

    it "reports nothing for a text the environment holds, parseable or not" do
      present = ["virtual:rbs-inline:/app/lib/m.rb", "module M\n  ITEM: Integer\nend\n"]
      env = env_with(present, unparseable.then { |name, _| [name, "module X\nend\n"] })
      expect(described_class.derive(env, [present, unparseable])).to be_empty
    end

    it "reports nothing for an empty text" do
      expect(derive(env_with, ["virtual:rbs-inline:/app/lib/empty.rb", ""])).to be_empty
    end

    it "refuses invalid UTF-8 before the parser sees it, as unparseable" do
      expect(derive(env_with, not_utf8))
        .to eq([[not_utf8.first, described_class::UNPARSEABLE, "the text is not valid UTF-8"]])
    end

    it "with no built environment, names the unparseable drops and cannot name a collision" do
      collider = ["virtual:rbs-inline:/app/lib/m.rb", "module M\n  ITEM: Integer\nend\n"]
      rows = described_class.derive(nil, [unparseable, collider])
      expect(rows.map(&:first)).to eq([unparseable.first])
      expect(rows.first[1]).to eq(described_class::UNPARSEABLE)
    end

    it "returns the rows sorted by name, whatever order the inputs arrive in" do
      collider = ["virtual:rbs-inline:/app/lib/z.rb", "module Z\n  ITEM: Integer\nend\n"]
      rows = derive(env_with, collider, unparseable)
      expect(rows.map(&:first)).to eq(rows.map(&:first).sort)
    end

    it "is frozen" do
      expect(derive(env_with, unparseable)).to be_frozen
    end

    describe "a collision" do
      let(:sig_mirror) { "module M\n  ITEM: Integer\n  def self.f: () -> Integer\nend\n" }
      let(:inline) do
        ["virtual:rbs-inline:/app/lib/m.rb", "module M\n  ITEM: Integer\n  def self.f: () -> Integer\nend\n"]
      end

      it "loses nothing when the environment declares every declaration the source carried (the RBS::Inline layout)" do
        rows = derive(env_with(["sig/m.rbs", sig_mirror]), inline)
        expect(rows.size).to eq(1)
        expect(rows.first[2][:losses]).to be_empty
        expect(described_class.reportable(rows)).to be_empty
      end

      it "loses the method the environment does not declare, and names the source that holds the class" do
        partial = "module M\n  ITEM: Integer\nend\n"
        rows = derive(env_with(["sig/m.rbs", partial]), inline)
        expect(rows.first[2][:losses]).to eq(["method M.f"])
        expect(rows.first[2][:winner]).to eq("sig/m.rbs")
        expect(described_class.reportable(rows)).to eq(rows)
      end

      it "loses a method the sig/ does not declare even when it declares another method of the same module" do
        other = "module M\n  ITEM: Integer\n  def self.g: () -> Integer\nend\n"
        rows = derive(env_with(["sig/m.rbs", other]), inline)
        expect(rows.first[2][:losses]).to eq(["method M.f"])
      end

      it "loses a class that the environment declares as a module (a kind mismatch), naming the other source" do
        rows = derive(env_with(["sig/m.rbs", "class M\nend\n"]),
                      ["virtual:rbs-inline:/app/lib/m.rb", "module M\nend\n"])
        expect(rows.first[2][:losses]).to eq(["module M"])
        expect(rows.first[2][:winner]).to eq("sig/m.rbs")
      end

      it "names an inline source as the winner, and says it is inline" do
        other = ["virtual:rbs-inline:/app/lib/a.rb", "module M\n  ITEM: Integer\nend\n"]
        rows = derive(env_with(other),
                      ["virtual:rbs-inline:/app/lib/b.rb", "module M\n  ITEM: Integer\n  def g: () -> Integer\nend\n"])
        expect(rows.first[2][:winner]).to eq("virtual:rbs-inline:/app/lib/a.rb")
        expect(described_class.line_for(*rows.first)).to include("/app/lib/a.rb (inline)")
      end

      it "loses a constant the environment does not declare" do
        rows = derive(env_with(["sig/m.rbs", "module M\nend\n"]),
                      ["virtual:rbs-inline:/app/lib/m.rb", "module M\n  ITEM: Integer\nend\n"])
        expect(rows.first[2][:losses]).to eq(["constant M::ITEM"])
      end
    end
  end

  describe ".reportable" do
    it "keeps every unparseable drop and every collision that lost something" do
      env = env_with(["sig/m.rbs", "module M\nend\n"])
      rows = derive(env, unparseable, ["virtual:rbs-inline:/app/lib/m.rb", "module M\n  ITEM: Integer\nend\n"])
      expect(described_class.reportable(rows).map(&:first)).to eq(rows.map(&:first))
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

  describe ".line_for" do
    it "names the file and the RBS error, and says the position is in the rendered RBS" do
      line = described_class.line_for("virtual:rbs-inline:/app/lib/s.rb", described_class::UNPARSEABLE, "Syntax error")
      expect(line).to eq(
        "/app/lib/s.rb: the RBS rendered from its annotations does not parse (the position is in that rendered RBS): " \
        "Syntax error"
      )
    end

    it "shows the project-relative path for a file under the working directory" do
      path = File.join(Dir.pwd, "lib", "m.rb")
      line = described_class.line_for("virtual:rbs-inline:#{path}", described_class::COLLISION,
                                      { losses: ["method M.f"], winner: "sig/m.rbs" })
      expect(line).to eq("lib/m.rb: method M.f lost to sig/m.rbs")
    end

    it "names the first three losses and counts the rest" do
      losses = %w[a b c d e].map { |n| "method M.#{n}" }
      line = described_class.line_for("virtual:rbs-inline:/app/lib/m.rb", described_class::COLLISION,
                                      { losses: losses, winner: nil })
      expect(line).to eq(
        "/app/lib/m.rb: method M.a, method M.b, method M.c, and 2 more lost to another signature source"
      )
    end
  end

  describe ".describe" do
    let(:rows) { (1..7).map { |i| ["virtual:rbs-inline:/app/lib/f#{i}.rb", described_class::UNPARSEABLE, "boom"] } }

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
