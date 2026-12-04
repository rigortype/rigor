# frozen_string_literal: true

require "fileutils"
require "json"
require "stringio"
require "tmpdir"

require "rbs"
require "rbs/cli"
require "rigor/cli"
require "rigor/language_server"
require "rigor/configuration"

# Issue #2728 — the "write the inferred signature" code action. Its text is pinned against `rigor sig-gen` itself:
# the method's line equals the one `sig-gen --print` prints, and the edited `sig/` file is what the writer's merge
# assembles. Specified in `docs/internal-spec/language-server.md` § "Writing the inferred signature".
RSpec.describe Rigor::LanguageServer::SignatureAction do
  let(:dir) { File.realpath(Dir.mktmpdir("rigor-lsp-signature-")) }
  let(:buffer_table) { Rigor::LanguageServer::BufferTable.new }
  let(:client) { described_class::Client.new(change_annotations: true, create_files: true) }
  let(:nested) do
    <<~RUBY
      module A
        class B
          attr_reader :size

          def label
            "x"
          end

          def count(a, *rest, key: 1, **opts, &blk)
            42
          end

          def self.build
            new
          end

          class << self
            def make
              :sym
            end
          end
        end
      end

      class A::C
        def flag
          true
        end
      end
    RUBY
  end

  around do |example|
    Dir.chdir(dir) do
      File.write(".rigor.yml", "paths:\n  - lib\n")
      example.run
    end
    FileUtils.rm_rf(dir)
  end

  def write(rel, text)
    FileUtils.mkdir_p(File.dirname(rel))
    File.binwrite(rel, text)
  end

  def uri_of(rel) = "file://#{File.join(dir, rel)}"

  def open_buffer(rel, bytes: File.binread(rel), version: 1)
    buffer_table.open(uri: uri_of(rel), bytes: bytes, version: version)
  end

  def project_context
    Rigor::LanguageServer::ProjectContext.new(configuration: Rigor::Configuration.load(nil))
  end

  # The actions for 0-based `line` of `rel`, opened from disk unless it is already open.
  def actions_at(rel, line, with: client)
    open_buffer(rel) unless buffer_table.open?(uri_of(rel))
    range = { start: { line: line, character: 0 }, end: { line: line, character: 0 } }
    described_class.new(buffer_table: buffer_table, project_context: project_context)
                   .provide(path: File.join(dir, rel), entry: buffer_table[uri_of(rel)], range: range, client: with)
  end

  def line_of(rel, needle) = File.readlines(rel).index { |line| line.include?(needle) }

  def run_cli(*argv)
    out = StringIO.new
    status = Rigor::CLI.start(argv, out: out, err: StringIO.new)
    [status, out.string]
  end

  # The line `rigor sig-gen --print` prints for `method` (`name` or `self.name`), stripped.
  def printed_line(rel, method)
    _, out = run_cli("sig-gen", "--print", rel)
    out.lines.map(&:strip).find { |line| line.start_with?("def #{method}:") }
  end

  # Whether `rbs -I sig validate` accepts the project's `sig/`: every type name a written line uses resolves.
  def rbs_valid?
    log = StringIO.new
    previous = RBS.logger_output
    RBS.logger_output = log
    status = RBS::CLI.new(stdout: StringIO.new, stderr: log).run(%w[-I sig validate])
    expect(status).to eq(0), log.string
    true
  ensure
    RBS.logger_output = previous
  end

  # The text the action's edit leaves in its `sig/` file, and that file's path.
  def applied(action)
    changes = action.dig(:edit, :documentChanges)
    edit_change = changes.find { |change| change[:textDocument] }
    target = Rigor::LanguageServer::Uri.to_path(edit_change.dig(:textDocument, :uri))
    before = changes.any? { |change| change[:kind] == "create" } ? "" : File.read(target)
    text = edit_change[:edits].reduce(before) do |acc, edit|
      Rigor::LanguageServer::IncrementalSync.apply(acc, edit.merge(text: edit[:newText]))
    end
    [text, target]
  end

  def inserted_lines(action)
    action.dig(:edit, :documentChanges).find { |change| change[:textDocument] }[:edits].map { |edit| edit[:newText] }
  end

  describe "the line it writes" do
    before { write("lib/a/b.rb", nested) }

    it "is the line `rigor sig-gen --print` prints, for every shape of def" do
      { "def label" => "label", "def count" => "count", "def self.build" => "self.build",
        "def make" => "self.make", "def flag" => "flag" }.each do |needle, method|
        expected = printed_line("lib/a/b.rb", method)
        expect(expected).not_to be_nil, "sig-gen printed no line for #{method}"

        action = actions_at("lib/a/b.rb", line_of("lib/a/b.rb", needle)).first
        expect(action).not_to be_nil, "no action for #{method}"
        expect(action[:kind]).to eq("refactor.rewrite")
        expect(applied(action).first.lines.map(&:strip)).to include(expected)
      end
    end

    it "creates the sig/ file sig-gen --write maps the source to, with the nesting the writer renders" do
      action = actions_at("lib/a/b.rb", line_of("lib/a/b.rb", "def label")).first
      create, edit = action.dig(:edit, :documentChanges)

      expect(create).to eq(kind: "create", uri: uri_of("sig/a/b.rbs"),
                           options: { overwrite: false, ignoreIfExists: false },
                           annotationId: described_class::ANNOTATION_ID)
      expect(edit[:textDocument]).to eq(uri: uri_of("sig/a/b.rbs"), version: nil)
      expect(applied(action).first).to eq("module A\n  class B\n    def label: () -> \"x\"\n  end\nend\n")
      expect(action[:title]).to eq("Write the inferred signature of A::B#label to sig/a/b.rbs")
    end

    it "asks the client to preview the edit" do
      action = actions_at("lib/a/b.rb", line_of("lib/a/b.rb", "def self.build")).first

      expect(action.dig(:edit, :changeAnnotations, described_class::ANNOTATION_ID))
        .to eq(label: "Write the inferred signature", needsConfirmation: true,
               description: "def self.build: () -> A::B")
      expect(action.dig(:edit, :documentChanges, 1, :edits, 0, :annotationId)).to eq(described_class::ANNOTATION_ID)
    end

    it "offers one action per def the range touches, and none on a line outside every def" do
      range = { start: { line: line_of("lib/a/b.rb", "def label"), character: 0 },
                end: { line: line_of("lib/a/b.rb", "def count"), character: 0 } }
      open_buffer("lib/a/b.rb")
      entry = buffer_table[uri_of("lib/a/b.rb")]
      touched = described_class.new(buffer_table: buffer_table, project_context: project_context)
                               .provide(path: File.join(dir, "lib/a/b.rb"), entry: entry, range: range, client: client)

      expect(touched.map { |action| action[:title][/of (\S+)/, 1] }).to eq(%w[A::B#label A::B#count])
      expect(actions_at("lib/a/b.rb", line_of("lib/a/b.rb", "attr_reader"))).to eq([])
    end
  end

  describe "the class shells sig-gen writes beside a method" do
    before do
      write("lib/g.rb", <<~RUBY)
        class MyHash < Hash
        end

        class Sub < MyHash
          def z = 1
        end

        class G
          def make = MyHash.new
          def other = 1
        end
      RUBY
    end

    def created(needle) = applied(actions_at("lib/g.rb", line_of("lib/g.rb", needle)).first).first

    it "keeps the shell of a superclass the method's class descends from, and of a class its line names" do
      shell = "\n\nclass MyHash < ::Hash[untyped, untyped]\nend\n"
      expect(created("def z")).to eq("class Sub < ::MyHash\n  def z: () -> 1\nend#{shell}")
      expect(created("def make")).to eq("class G\n  def make: () -> MyHash\nend#{shell}")
    end

    it "leaves out a shell the method does not need" do
      expect(created("def other")).to eq("class G\n  def other: () -> 1\nend\n")
    end

    it "keeps a nested layout's shell that the line names qualified, rooted or bare" do
      write("lib/m.rb", <<~RUBY)
        module Outer
          Pair = Struct.new(:a, :b)

          class Maker
            def make_pair
              Pair.new(1, 2)
            end
          end
        end
      RUBY

      text, target = applied(actions_at("lib/m.rb", line_of("lib/m.rb", "def make_pair")).first)
      expect(text).to include("def make_pair: () -> Outer::Pair").and include("class Pair < ::Struct[untyped]")
      write(target, text)
      expect(rbs_valid?).to be(true)
    end
  end

  describe "an existing sig/ file" do
    before { write("lib/a/b.rb", nested) }

    it "gets the method inserted where the writer's merge puts it, beside the class's other members" do
      write("sig/a/b.rbs", "module A\n  class B\n    def label: () -> String\n  end\nend\n")

      action = actions_at("lib/a/b.rb", line_of("lib/a/b.rb", "def count")).first
      text, target = applied(action)

      expect(target).to eq(File.join(dir, "sig/a/b.rbs"))
      expect(action.dig(:edit, :documentChanges).size).to eq(1)
      expect(inserted_lines(action)).to eq(["    #{printed_line('lib/a/b.rb', 'count')}\n"])
      expect(text).to eq("module A\n  class B\n    def label: () -> String\n    " \
                         "#{printed_line('lib/a/b.rb', 'count')}\n  end\nend\n")
    end

    it "gets a new declaration when the file declares another class only" do
      write("sig/a/b.rbs", "class Other\n  def x: () -> Integer\nend\n")

      text, = applied(actions_at("lib/a/b.rb", line_of("lib/a/b.rb", "def flag")).first)

      expect(text).to eq("class Other\n  def x: () -> Integer\nend\n\n" \
                         "module A\n  class C\n    def flag: () -> true\n  end\nend\n")
    end

    it "keeps a CRLF file's line endings" do
      write("sig/a/b.rbs", "module A\r\n  class B\r\n    def label: () -> String\r\n  end\r\nend\r\n")

      action = actions_at("lib/a/b.rb", line_of("lib/a/b.rb", "def self.build")).first

      expect(applied(action).first).to eq("module A\r\n  class B\r\n    def label: () -> String\r\n    " \
                                          "def self.build: () -> A::B\r\n  end\r\nend\r\n")
    end

    it "is edited against its open buffer's version, and not at all while that buffer differs from disk" do
      sig = "module A\n  class B\n  end\nend\n"
      write("sig/a/b.rbs", sig)
      open_buffer("sig/a/b.rbs", version: 7)

      action = actions_at("lib/a/b.rb", line_of("lib/a/b.rb", "def label")).first
      expect(action.dig(:edit, :documentChanges, 0, :textDocument)).to eq(uri: uri_of("sig/a/b.rbs"), version: 7)

      buffer_table.change(uri: uri_of("sig/a/b.rbs"), bytes: "#{sig}\n", version: 8)
      expect(actions_at("lib/a/b.rb", line_of("lib/a/b.rb", "def label"))).to eq([])
    end

    # Review of #3499 — the merge yields no action for a sig file with a BOM today, so the edit is built directly from
    # a merge result that inserts on line 0 after `<BOM>class Other`. An open buffer equals the disk bytes, BOM
    # included, so its client holds U+FEFF: the insertion is at unit 12. A file not open is positioned as a client
    # will open it, without the BOM: unit 11.
    it "positions a line-0 insertion after the BOM an open buffer holds, and without it for a file not open" do
      write("sig/a/b.rbs", "\uFEFFclass Other end\n")
      target = File.join(dir, "sig/a/b.rbs")
      result = Struct.new(:content).new("\uFEFFclass Other def x: () -> 1 end\n")
      action = described_class.new(buffer_table: buffer_table, project_context: nil)
      start = lambda do
        action.send(:update_changes, result, target, uri_of("sig/a/b.rbs")).first.dig(:edits, 0, :range, :start)
      end

      closed = start.call
      open_buffer("sig/a/b.rbs")

      expect([closed, start.call]).to eq([{ line: 0, character: 11 }, { line: 0, character: 12 }])
    end

    it "routes a reopened class's method to the file that already declares the class" do
      write("sig/a/b.rbs", "module A\n  class B\n    def label: () -> String\n  end\nend\n")
      write("lib/a/more.rb", "module A\n  class B\n    def extra\n      1.5\n    end\n  end\nend\n")

      text, target = applied(actions_at("lib/a/more.rb", 2).first)

      expect(target).to eq(File.join(dir, "sig/a/b.rbs"))
      expect(text).to include("    def label: () -> String\n    #{printed_line('lib/a/more.rb', 'extra')}\n")
    end

    it "is not created while the editor holds it open and unsaved" do
      open_buffer("sig/a/b.rbs", bytes: "", version: 1)

      expect(actions_at("lib/a/b.rb", line_of("lib/a/b.rb", "def label"))).to eq([])
    end

    it "is left alone when the merge would also repair a generic class's bare header" do
      write("lib/ext.rb", "class Array\n  def tag = :t\nend\n")
      write("sig/ext.rbs", "class Array\nend\n")

      expect { expect(actions_at("lib/ext.rb", 1)).to eq([]) }.to output(/GenericParameterMismatchError/).to_stderr
    end

    it "is left alone when the merge would do more than insert the method" do
      write("sig/a/b.rbs", "module A\nend\n\nclass A::B\n  def label: () -> String\nend\n")

      expect(actions_at("lib/a/b.rb", line_of("lib/a/b.rb", "def count"))).to eq([])
    end

    it "is left alone when it does not parse" do
      write("sig/a/b.rbs", "module A\n  class B\n    def label: (\n")

      expect { expect(actions_at("lib/a/b.rb", line_of("lib/a/b.rb", "def count"))).to eq([]) }
        .to output(/QUARANTINED/).to_stderr
    end

    it "offers nothing for a method it already declares" do
      write("sig/a/b.rbs", "module A\n  class B\n    def label: () -> String\n  end\nend\n")

      expect(actions_at("lib/a/b.rb", line_of("lib/a/b.rb", "def label"))).to eq([])
    end
  end

  describe "what sig-gen would not write" do
    it "offers nothing for an inline-annotated, private, initialize, top-level, untyped or other-object def" do
      write("lib/c.rb", <<~RUBY)
        class C
          #: () -> Integer
          def annotated = 1

          def initialize(a)
            @a = a
          end

          def untyped_one(x) = x

          private

          def hidden = 2
        end

        def top = 3

        OBJ = Object.new
        def OBJ.peek = 4
      RUBY

      %w[annotated initialize untyped_one hidden top OBJ.peek].each do |name|
        expect(actions_at("lib/c.rb", line_of("lib/c.rb", "def #{name}"))).to eq([]), "offered for #{name}"
      end
    end

    it "follows sig-gen inside Struct.new and Class.new blocks: an action exactly where it prints a line" do
      write("lib/d.rb", <<~RUBY)
        Point = Struct.new(:x, :y) do
          def sum = 3
        end

        Anon = Class.new do
          def anon = 4
        end
      RUBY

      { "sum" => "def sum", "anon" => "def anon" }.each do |method, needle|
        offered = !actions_at("lib/d.rb", line_of("lib/d.rb", needle)).empty?
        expect(offered).to eq(!printed_line("lib/d.rb", method).nil?), "disagrees with sig-gen on #{method}"
      end
    end

    it "offers nothing in a project with the effects: opt-in, where sig-gen would annotate from a whole check" do
      write("lib/e.rb", "class E\n  def ok = 1\nend\n")
      expect(actions_at("lib/e.rb", 1)).not_to be_empty

      File.write(".rigor.yml", "paths:\n  - lib\neffects: {}\n")
      expect(actions_at("lib/e.rb", 1)).to eq([])
    end

    # #3665 — under effects on by default (simulated by the bleeding-edge feature) the editor drops effects, and
    # with no `effects:` block written the action is offered as it was before collection was on.
    it "offers the action when effects are on only by default" do
      write("lib/e.rb", "class E\n  def ok = 1\nend\n")
      File.write(".rigor.yml", "paths:\n  - lib\nbleeding_edge:\n  - effects-on-by-default\n")
      expect(Rigor::Configuration.load(nil).effects_enabled?).to be(true)

      expect(actions_at("lib/e.rb", 1)).not_to be_empty
    end

    it "does not run sig-gen over a file that does not parse" do
      write("lib/e.rb", "class E\n  def ok = 1\n")
      allow(Rigor::SigGen::Generator).to receive(:new).and_call_original

      expect(actions_at("lib/e.rb", 1)).to eq([])
      expect(Rigor::SigGen::Generator).not_to have_received(:new)
    end

    it "offers nothing for a buffer with a syntax error, or one that differs from the file on disk" do
      write("lib/e.rb", "class E\n  def ok = 1\nend\n")
      open_buffer("lib/e.rb", bytes: "class E\n  def ok = 1\n")
      expect(actions_at("lib/e.rb", 1)).to eq([])

      buffer_table.change(uri: uri_of("lib/e.rb"), bytes: "class E\n  def ok = 2\nend\n", version: 2)
      expect(actions_at("lib/e.rb", 1)).to eq([])

      buffer_table.change(uri: uri_of("lib/e.rb"), bytes: File.binread("lib/e.rb"), version: 3)
      expect(actions_at("lib/e.rb", 1)).not_to be_empty
    end
  end

  describe "the client capabilities it needs" do
    before { write("lib/a/b.rb", nested) }

    it "declines without change annotations, and declines to create a file without resource operations" do
      line = line_of("lib/a/b.rb", "def label")
      expect(actions_at("lib/a/b.rb", line, with: described_class::Client.new(change_annotations: false,
                                                                              create_files: true))).to eq([])
      expect(actions_at("lib/a/b.rb", line, with: described_class::Client.new(change_annotations: true,
                                                                              create_files: false))).to eq([])

      write("sig/a/b.rbs", "module A\n  class B\n  end\nend\n")
      expect(actions_at("lib/a/b.rb", line, with: described_class::Client.new(change_annotations: true,
                                                                              create_files: false))).not_to be_empty
    end
  end

  describe "what the line is computed from" do
    it "reads the other files as they are now, on every request" do
      write("lib/helper.rb", "class Helper\n  def size\n    3\n  end\nend\n")
      write("lib/box.rb", "class Box\n  def width\n    Helper.new.size\n  end\nend\n")
      open_buffer("lib/box.rb")
      action = described_class.new(buffer_table: buffer_table, project_context: project_context)
      request = lambda do
        action.provide(path: File.join(dir, "lib/box.rb"), entry: buffer_table[uri_of("lib/box.rb")],
                       range: { start: { line: 1, character: 0 }, end: { line: 1, character: 0 } }, client: client)
              .map { |offered| offered.dig(:edit, :changeAnnotations, described_class::ANNOTATION_ID, :description) }
      end

      expect(request.call).to eq(["def width: () -> 3"])
      write("lib/helper.rb", "class Helper\n  def size\n    \"x\"\n  end\nend\n")
      expect(request.call).to eq(["def width: () -> \"x\""])
    end

    it "hands sig-gen the warm context's discovery tables, which carry another file's declarations" do
      write("lib/helper.rb", "class Helper\n  def size = 3\nend\n")
      write("lib/box.rb", "class Box\n  def width = Helper.new.size\nend\n")
      allow(Rigor::SigGen::Generator).to receive(:new).and_call_original

      expect(applied(actions_at("lib/box.rb", 1).first).first).to include("def width: () -> 3")
      expect(Rigor::SigGen::Generator).to have_received(:new) do |**args|
        expect(args[:project_tables]).to include(:discovered_classes)
        expect(args[:project_tables][:discovered_classes].keys).to include("Helper", "Box")
      end
    end

    it "offers nothing when sig-gen would write an annotation line with the method" do
      write("lib/e.rb", "class E\n  def ok = 1\nend\n")
      allow_any_instance_of(Rigor::SigGen::Generator).to receive(:run).and_wrap_original do |run| # rubocop:disable RSpec/AnyInstance
        run.call.map { |candidate| candidate.with_effect_annotation(["%a{pure}"], :emitted) }
      end

      expect(actions_at("lib/e.rb", 1)).to eq([])
    end
  end

  describe "the round trip through rigor check" do
    def check_diagnostics
      _, out = run_cli("check", "--no-cache", "--format", "json")
      JSON.parse(out).fetch("diagnostics").map { |row| row.slice("path", "line", "rule", "message") }
    end

    let(:source) do
      <<~RUBY
        class F
          attr_reader :size

          def initialize = @size = 1

          def name = "f"

          def shout(suffix = "!")
            name.upcase + suffix
          end

          def broken = 1.no_such_method
        end

        Point = Struct.new(:x, :y) do
          def sum = 3
        end

        class User
          def run
            f = F.new
            [f.shout, f.name, f.size, Point.new(1, 2).x, Point.new(1, 2).sum]
          end
        end
      RUBY
    end

    it "adds no diagnostic once the edit is written, one method at a time, while the rest stay undeclared" do
      write("lib/f.rb", source)
      before = check_diagnostics
      expect(before.map { |row| row["rule"] }).to include("call.undefined-method")

      [%w[name sig/f.rbs], %w[sum sig/f.rbs], %w[shout sig/f.rbs]].each do |method, sig|
        text, target = applied(actions_at("lib/f.rb", line_of("lib/f.rb", "def #{method}")).first)
        expect(target).to eq(File.join(dir, sig))
        write(target, text)
        expect(check_diagnostics - before).to eq([]), "a diagnostic appeared after writing #{method}"
        expect(rbs_valid?).to be(true)
      end

      expect(File.read("sig/f.rbs")).to eq("class F\n  def name: () -> \"f\"\n  def shout: (?untyped) -> String\n" \
                                           "end\n\nclass Point < ::Struct[untyped]\n  def sum: () -> 3\nend\n")
    end
  end
end
