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
  # The core and stdlib signatures are loaded, so the definitions a loss check asks for build as they do in a run.
  # RBS 4.x registers a parsed source with `add_source`; RBS 3.x has neither `RBS::Source` nor `add_source` and takes
  # `add_signature` (the same branch as RbsLoader.add_parsed_decls), so the helper runs under both lines of the
  # gemspec's supported range (the rbs-compat CI job).
  def env_with(*sources)
    env = RBS::Environment.from_loader(RBS::EnvironmentLoader.new)
    sources.each do |name, text|
      buffer = RBS::Buffer.new(name: name, content: text)
      _buffer, directives, decls = RBS::Parser.parse_signature(buffer)
      if env.respond_to?(:add_source)
        env.add_source(RBS::Source::RBS.new(buffer, directives, decls))
      else
        env.add_signature(buffer: buffer, directives: directives, decls: decls)
      end
    end
    env.resolve_type_names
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
      # The parser's internal buffer name is not shown to the user.
      expect(detail).not_to include("rigor: inline check")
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

      it "loses the attr_reader and attr_accessor methods the environment does not declare (p_attr)" do
        sig = "module A\n  DUP: Integer\n  class R\n  end\nend\n"
        inline = ["virtual:rbs-inline:/app/lib/a.rb",
                  "module A\n  DUP: Integer\n  class R\n    attr_reader x: Integer\n    " \
                  "attr_accessor y: String\n  end\nend\n"]
        rows = derive(env_with(["sig/a.rbs", sig]), inline)
        expect(rows.first[2][:losses]).to eq(["method A::R#x", "method A::R#y", "method A::R#y="])
        expect(rows.first[2][:winner]).to eq("sig/a.rbs")
      end

      it "counts every lost member of a mixed collision: mixins, ivars and methods" do
        inline = ["virtual:rbs-inline:/app/lib/m.rb",
                  "class M\n  include Enumerable\n  @iv: Integer\n  def f: () -> Integer\nend\n"]
        rows = derive(env_with(["sig/m.rbs", "class M\nend\n"]), inline)
        expect(rows.first[2][:losses]).to eq(["include Enumerable in M", "ivar @iv in M", "method M#f"])
      end

      it "loses nothing when sig/ spells every member differently and the built definitions agree (the mirror)" do
        sig = <<~RBS
          class Mir
            def v: () -> Integer
            def get: () -> Integer
            def fetch: () -> Integer
            def self.sym: () -> Integer
            def sym: () -> Integer
            def age: () -> Integer
            def age=: (Integer) -> Integer
          end
        RBS
        inline = ["virtual:rbs-inline:/app/lib/mir.rb", <<~RBS]
          class Mir
            attr_reader v: Integer
            def get: () -> Integer
            alias fetch get
            def self?.sym: () -> Integer
            attr_accessor age: Integer
          end
        RBS
        rows = derive(env_with(["sig/mir.rbs", sig]), inline)
        expect(rows.first[2][:losses]).to be_empty
        expect(described_class.reportable(rows)).to be_empty
      end

      # A class whose definition fails to build for a reason unrelated to the drop is the environment's own diagnostic
      # (rbs.coverage.definition-build-failed): no loss row is raised on top of it.
      it "raises no loss for a class whose definition fails to build for an unrelated sig/ reason" do
        sig = "class Bad < Nope\nend\n"
        inline = ["virtual:rbs-inline:/app/lib/bad.rb", "class Bad\n  def f: () -> Integer\nend\n"]
        rows = derive(env_with(["sig/bad.rbs", sig]), inline)
        expect(rows.first[2][:losses]).to be_empty
      end

      it "keeps the method kind: an instance method is lost when the environment declares only the singleton one" do
        rows = derive(env_with(["sig/m.rbs", "module M\n  def self.f: () -> Integer\nend\n"]),
                      ["virtual:rbs-inline:/app/lib/m.rb", "module M\n  def f: () -> Integer\nend\n"])
        expect(rows.first[2][:losses]).to eq(["method M#f"])
      end

      it "loses an attr_writer method the environment does not declare" do
        rows = derive(env_with(["sig/w.rbs", "class W\nend\n"]),
                      ["virtual:rbs-inline:/app/lib/w.rb", "class W\n  attr_writer w: Integer\nend\n"])
        expect(rows.first[2][:losses]).to eq(["method W#w="])
      end

      it "loses an alias name the environment does not declare, even when its target is declared" do
        rows = derive(env_with(["sig/x.rbs", "class X\n  def get: () -> Integer\nend\n"]),
                      ["virtual:rbs-inline:/app/lib/x.rb",
                       "class X\n  def get: () -> Integer\n  alias fetch get\nend\n"])
        expect(rows.first[2][:losses]).to eq(["method X#fetch"])
      end

      it "compares the singleton side of a self?. member: a singleton method the environment lacks is lost" do
        rows = derive(env_with(["sig/s.rbs", "class S\n  def sym: () -> Integer\nend\n"]),
                      ["virtual:rbs-inline:/app/lib/s.rb", "class S\n  def self?.sym: () -> Integer\nend\n"])
        expect(rows.first[2][:losses]).to eq(["method S.sym"])
      end

      # The herb shape: the environment declares the same include, but its name is absolute and the dropped source's is
      # relative. Only the prepend the environment lacks is a loss.
      it "does not report a mixin the environment declares, and still reports one it lacks" do
        rows = derive(env_with(["sig/box.rbs", "class Box\n  include Comparable\nend\n"]),
                      ["virtual:rbs-inline:/app/lib/box.rb",
                       "class Box\n  include Comparable\n  prepend Kernel\nend\n"])
        expect(rows.first[2][:losses]).to eq(["prepend Kernel in Box"])
      end

      it "reports a mixin of the same kind that the environment declares under a different name" do
        rows = derive(env_with(["sig/box.rbs", "class Box\n  include Enumerable\nend\n"]),
                      ["virtual:rbs-inline:/app/lib/box.rb", "class Box\n  include Comparable\nend\n"])
        expect(rows.first[2][:losses]).to eq(["include Comparable in Box"])
      end

      it "resolves a relative mixin name against the absolute one the environment declares" do
        sig = "module N\n  module Colors\n  end\n  class Box\n    include ::N::Colors\n  end\nend\n"
        inline = ["virtual:rbs-inline:/app/lib/n.rb", "module N\n  class Box\n    include Colors\n  end\nend\n"]
        rows = derive(env_with(["sig/n.rbs", sig]), inline)
        expect(rows.first[2][:losses]).to be_empty
      end

      it "does not report an ivar that an attr_* of the environment declares" do
        rows = derive(env_with(["sig/box.rbs", "class Box\n  attr_reader v: Integer\nend\n"]),
                      ["virtual:rbs-inline:/app/lib/box.rb",
                       "class Box\n  @v: Integer\n  attr_reader v: Integer\nend\n"])
        expect(rows.first[2][:losses]).to be_empty
      end

      it "names the inline source that owns the colliding name when the lost class has no owner" do
        tool_a = ["virtual:rbs-inline:/app/lib/tool_a.rb", "ROOT: String\nVERSION: String\nclass ToolA\nend\n"]
        tool_b = ["virtual:rbs-inline:/app/lib/tool_b.rb", "ROOT: String\nVERSION: String\nclass ToolB\nend\n"]
        rows = derive(env_with(tool_b), tool_a, tool_b)
        expect(rows.first[2][:losses]).to eq(["class ToolA"])
        expect(rows.first[2][:winner]).to eq(tool_b.first)
      end

      it "names the colliding constant and the other inline source that declares it" do
        tool_a = ["virtual:rbs-inline:/app/lib/tool_a.rb",
                  "ROOT: String\nVERSION: String\nclass ToolA\n  def go: () -> Integer\nend\n"]
        tool_b = ["virtual:rbs-inline:/app/lib/tool_b.rb",
                  "ROOT: String\nVERSION: String\nclass ToolB\n  def go: () -> Integer\nend\n"]
        rows = derive(env_with, tool_a, tool_b)
        a_row = rows.find { |name, _reason, _detail| name == tool_a.first }
        expect(a_row[2][:losses]).to eq(["constant ROOT", "constant VERSION", "class ToolA"])
        expect(a_row[2][:winner]).to eq(tool_b.first)
        expect(described_class.line_for(*a_row))
          .to eq("/app/lib/tool_a.rb: constant ROOT, constant VERSION, class ToolA lost to /app/lib/tool_b.rb (inline)")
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
