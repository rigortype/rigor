# frozen_string_literal: true

require "fileutils"
require "json"
require "stringio"
require "tmpdir"

require "rigor/cli"
require "rigor/mcp"

# ADR-142 WD6 (#4183) — `rigor mcp` holds one project world for the navigation tools; contract
# `docs/internal-spec/mcp.md` § "The held world". Every example asks one server object twice over real files and
# compares each document with a fresh command's over the same disk state.
RSpec.describe Rigor::MCP::Server do
  subject(:server) { described_class.new(err: StringIO.new) }

  # Every environment the server's calls built. The command run beside each call builds one too and is not counted.
  let(:builds) { [] }
  let(:calling) { { server: false } }

  around do |example|
    Dir.mktmpdir("rigor-mcp-held") do |dir|
      Dir.chdir(dir) { example.run }
    end
  end

  before do
    write(".rigor.yml", "paths:\n  - lib\n")
    write("lib/a.rb", <<~RUBY)
      class Target
        def go = 1
      end

      class Rival
        def go = 2
      end

      class Use
        def run = helper.go

        def other = Target.new.go
      end
    RUBY

    allow(Rigor::ProjectEnvironment).to receive(:for_scan).and_wrap_original do |original, *arguments|
      builds << arguments.first if calling[:server]
      original.call(*arguments)
    end
  end

  def write(path, source)
    FileUtils.mkdir_p(File.dirname(path))
    File.binwrite(path, source)
  end

  def tool_call(name, arguments)
    calling[:server] = true
    response = server.handle({ "id" => 1, "method" => "tools/call",
                               "params" => { "name" => name, "arguments" => arguments } })
    JSON.parse(JSON.generate(response))
  ensure
    calling[:server] = false
  end

  def document(name, arguments)
    result = tool_call(name, arguments).fetch("result")
    expect(result.fetch("isError")).to be(false), result.inspect
    JSON.parse(result.fetch("content").first.fetch("text"))
  end

  def cli_output(*argv)
    out = StringIO.new
    Rigor::CLI.new(argv, out: out, err: StringIO.new).run
    out.string
  end

  # The server's document and the command's, which must be the same one.
  def answer(tool, target, config: nil)
    command = tool.delete_prefix("rigor_")
    key = command == "symbols" ? "query" : "target"
    over_mcp = document(tool, { key => target, "config" => config }.compact)
    flags = config ? ["--config=#{config}"] : []
    expect(over_mcp).to eq(JSON.parse(cli_output(command, "--format=json", *flags, "--", target)))
    over_mcp
  end

  def references(**) = answer("rigor_references", "Target#go", **)

  # `[bound calls, unresolved, foreign]` of `Target#go`, which turn on what `helper` in lib/a.rb is typed as:
  # unresolved while nothing types it, bound as a Target, foreign as a Rival (whose own def is one foreign row).
  def helper_counts(**) = references(**).fetch("counts").values_at("bound_calls", "unresolved", "foreign")

  # Every context the server's calls made.
  def spy_on_contexts
    [].tap do |contexts|
      allow(Rigor::LanguageServer::ProjectContext).to receive(:new).and_wrap_original do |original, **arguments|
        original.call(**arguments).tap { |context| contexts << context if calling[:server] }
      end
    end
  end

  describe "while nothing moves" do
    it "answers from the world it built for the first call" do
      references
      answer("rigor_definition", "Target#go")
      answer("rigor_definition", "Rival#go")
      answer("rigor_definition", "lib/a.rb:12:26")
      references

      expect(builds.size).to eq(1)
    end

    it "keeps the world across a target the command refuses as written" do
      references
      expect(tool_call("rigor_definition", { "target" => "nope.rb:1:1" }).dig("result", "isError")).to be(true)
      references

      expect(builds.size).to eq(1)
    end

    it "keeps no position index between calls" do
      answer("rigor_definition", "lib/a.rb:12:26")
      held = server.instance_variable_get(:@navigation_world).instance_variable_get(:@held)
      indexes = held.context.instance_variable_get(:@positions)

      expect(indexes.instance_variable_get(:@slots)).to be_empty
    end

    it "reads each file's mixin calls once, for references and widened definitions together" do
      write("lib/a.rb", "#{File.read('lib/a.rb')}\nmodule Loud\n  def shout = 1\nend\n")
      scans = spy_on_mixin_scans
      references
      expect(scans.size).to eq(1)
      references
      document("rigor_definition", { "target" => "Loud#shout", "overrides" => true })

      expect(scans.size).to eq(1)
    end
  end

  # The bytes of every mixin scan the server's calls ran.
  def spy_on_mixin_scans
    [].tap do |scans|
      allow(Rigor::References::MixinScan).to receive(:scan).and_wrap_original do |original, bytes, **options|
        scans << bytes if calling[:server]
        original.call(bytes, **options)
      end
    end
  end

  describe "an edit between two calls" do
    it "is seen in a source file" do
      before = references
      write("lib/a.rb", "#{File.read('lib/a.rb')}\nTarget.new.go\n")

      expect(references).not_to eq(before)
    end

    it "is seen in a source file rewritten to the same size with the same modification time" do
      before = answer("rigor_symbols", "Rival")
      stamp = File.mtime("lib/a.rb")
      write("lib/a.rb", File.read("lib/a.rb").sub("class Rival", "class Rivet"))
      File.utime(stamp, stamp, "lib/a.rb")

      expect(answer("rigor_symbols", "Rivet").fetch("symbols")).not_to be_empty
      expect(answer("rigor_symbols", "Rival")).not_to eq(before)
    end

    it "is seen in a file added and in a file deleted" do
      expect(answer("rigor_symbols", "Added").fetch("symbols")).to be_empty
      write("lib/added.rb", "class Added\nend\n")
      expect(answer("rigor_symbols", "Added").fetch("symbols")).not_to be_empty
      File.delete("lib/added.rb")

      expect(answer("rigor_symbols", "Added").fetch("symbols")).to be_empty
    end

    it "is seen in a file made unparseable and then restored" do
      source = File.read("lib/a.rb")
      before = references
      write("lib/a.rb", "class (\n#{source}")
      expect(references).not_to eq(before)
      write("lib/a.rb", source)

      expect(references).to eq(before)
    end

    it "is seen in a path added to the configuration" do
      write("extra/more.rb", "class More\nend\n")
      expect(answer("rigor_symbols", "More").fetch("symbols")).to be_empty
      write(".rigor.yml", "paths:\n  - lib\n  - extra\n")

      expect(answer("rigor_symbols", "More").fetch("symbols")).not_to be_empty
    end

    it "is seen in the configuration by the typed tools" do
      expect(helper_counts).to eq([1, 1, 1])
      write("extra/more.rb", "class Use\n  def helper = Rival.new\nend\n")
      write(".rigor.yml", "paths:\n  - lib\n  - extra\n")

      expect(helper_counts).to eq([1, 0, 2])
    end

    it "is seen in a signature file" do
      write("sig/use.rbs", "class Use\n  def helper: () -> Target\nend\n")
      expect(helper_counts).to eq([2, 0, 1])
      write("sig/use.rbs", "class Use\n  def helper: () -> Rival\nend\n")

      expect(helper_counts).to eq([1, 0, 2])
    end

    # The held world keeps what it read of the files outside `paths:`, so this is the one place a rewrite that keeps
    # size and modification time could answer from an earlier call.
    it "is seen in a file outside the configured paths rewritten to the same size with the same modification time" do
      write("other/sub.rb", "class Sub < Target\n  def go = 3\nend\n")
      expect(overridden_outside?).to be(true)
      stamp = File.mtime("other/sub.rb")
      write("other/sub.rb", "class Sub < Target\n  def no = 3\nend\n")
      File.utime(stamp, stamp, "other/sub.rb")

      expect(overridden_outside?).to be(false)
    end

    # What a kept mixin scan could hide: the call that opens the module's includer set is written, and then removed,
    # in a file outside `paths:`.
    it "is seen in a mixin call added to and removed from a file outside the configured paths" do
      write("lib/loud.rb", "module Loud\n  def shout = 1\nend\n")
      write("other/mix.rb", "x.freeze(Loud)\n")
      expect(includers_open?).to be(false)
      write("other/mix.rb", "x.extend(Loud)\n")
      expect(includers_open?).to be(true)
      write("other/mix.rb", "x.freeze(Loud)\n")

      expect(includers_open?).to be(false)
    end

    def includers_open?
      over_mcp = document("rigor_definition", { "target" => "Loud#shout", "overrides" => true })
      expect(over_mcp).to eq(JSON.parse(cli_output("definition", "--format=json", "--overrides", "Loud#shout")))
      over_mcp.fetch("includers_open")
    end

    def overridden_outside?
      arguments = { "target" => "Target#go", "overrides" => true }
      over_mcp = document("rigor_definition", arguments)
      expect(over_mcp).to eq(JSON.parse(cli_output("definition", "--format=json", "--overrides", "Target#go")))
      over_mcp.fetch("outside_definers_possible")
    end

    it "rebuilds on every call when the world key cannot be computed" do
      allow(Rigor::Cache::IncrementalSnapshot).to receive(:fingerprint).and_return(nil)
      references
      references

      expect(builds.size).to eq(2)
    end

    # No navigation answer turns on a `pre_eval:` file alone, so what is seen here is the world built again.
    it "is seen in a pre_eval file" do
      write(".rigor.yml", "paths:\n  - lib\npre_eval:\n  - patch.rb\n")
      write("patch.rb", "class Use\n  def helper = Target.new\nend\n")
      references
      references
      expect(builds.size).to eq(1)
      write("patch.rb", "class Use\n  def helper = Rival.new\nend\n")
      references

      expect(builds.size).to eq(2)
    end

    # The lockfile decides which bundled gem signatures the environment loads.
    it "is seen in Gemfile.lock" do
      write(".rigor.yml", "paths:\n  - lib\nbundler:\n  bundle_path: vendor/bundle\n")
      write("vendor/bundle/ruby/4.0.0/gems/helpers-1.0.0/sig/helpers.rbs",
            "class Use\n  def helper: () -> Rival\nend\n")
      write("Gemfile.lock", lockfile("other (1.0.0)"))
      expect(helper_counts).to eq([1, 1, 1])
      write("Gemfile.lock", lockfile("helpers (1.0.0)"))

      expect(helper_counts).to eq([1, 0, 2])
    end

    def lockfile(spec)
      "GEM\n  remote: https://rubygems.org/\n  specs:\n    #{spec}\n\nPLATFORMS\n  ruby\n\nDEPENDENCIES\n"
    end

    # A plugin that synthesizes methods (ADR-16) has the project scan read the sources, so the world is rebuilt for
    # a source edit under one, and only then. One plugin per kind of template a manifest can declare.
    { "rigor-dry-struct" => "heredoc templates", "rigor-devise" => "trait registries",
      "rigor-mangrove" => "nested class templates" }.each do |plugin, templates|
      it "rebuilds for a source edit under a plugin that synthesizes from #{templates}" do
        write(".rigor.yml", "paths:\n  - lib\nplugins:\n  - #{plugin}\n")
        references
        references
        expect(builds.size).to eq(1)
        write("lib/point.rb", "class Point\nend\n")
        references
        write("lib/point.rb", "class Paint\nend\n")
        references

        expect(builds.size).to eq(3)
      end
    end

    it "does not rebuild for a source edit otherwise" do
      references
      write("lib/a.rb", "#{File.read('lib/a.rb')}\n")
      references

      expect(builds.size).to eq(1)
    end

    it "rebuilds every call when gem sources are walked, which nothing watches" do
      write(".rigor.yml", "paths:\n  - lib\ndependencies:\n  source_inference:\n    - gem: rake\n")
      references
      references

      expect(builds.size).to eq(2)
    end
  end

  # A filesystem that keeps whole seconds answers one stat tuple for two same-size writes in one second (#1586). The
  # plugin's files are presented with such a tuple, held still: this filesystem's times would move.
  describe "a filesystem that keeps whole seconds" do
    let(:sig_file) { File.join(Dir.pwd, "sorbet/rbi/use.rbi") }

    before { write(".rigor.yml", "paths:\n  - lib\nplugins:\n  - rigor-sorbet\n") }

    def sig(type) = "# typed: true\nclass Use\n  extend T::Sig\n  sig { returns(#{type}) }\n  def helper; end\nend\n"

    # Every `File.stat` of the signature file from here on answers these times, its size and inode as they are now.
    def hold_stat(at, changed: at)
      real = File.stat(sig_file)
      held = instance_double(File::Stat, size: real.size, ino: real.ino, mtime: at, ctime: changed, file?: true,
                                         directory?: false, ftype: "file")
      allow(File).to receive(:stat).and_call_original
      allow(File).to receive(:stat).with(sig_file).and_return(held)
    end

    it "sees a plugin's file rewritten to the same size under an unmoved tuple" do
      write(sig_file, sig("Target"))
      hold_stat(Time.at(Time.now.to_i - 60))
      expect(helper_counts).to eq([2, 0, 1])
      write(sig_file, sig(" Rival"))

      expect(helper_counts).to eq([1, 0, 2])
    end

    # A listing row holds tuples and no bytes, so while a listed file's second is too near the build to be settled,
    # the world is built again.
    it "builds the world again while a file a plugin lists is not settled" do
      write(sig_file, sig("Target"))
      hold_stat(Time.at(Time.now.to_i))
      references
      references

      expect(builds.size).to eq(2)
    end

    # An mtime in the future (an archive, a volume read in another time zone) never settles; the change time does.
    it "holds the world over a listed file dated in the future" do
      write(sig_file, sig("Target"))
      hold_stat(Time.at(Time.now.to_i + 86_400), changed: Time.at(Time.now.to_i - 60))
      references
      references
      references

      expect(builds.size).to eq(1)
    end

    it "holds the world once the listed files are settled" do
      write(sig_file, sig("Target"))
      hold_stat(Time.at(Time.now.to_i - 60))
      references
      references
      references

      expect(builds.size).to eq(1)
    end
  end

  describe "another configuration" do
    before do
      write("one.yml", "paths:\n  - lib\n")
      write("two.yml", "paths:\n  - lib\n")
    end

    it "does not share the world, and the first one answers again after it" do
      references(config: "one.yml")
      references(config: "two.yml")
      references(config: "one.yml")

      expect(builds.size).to eq(3)
    end

    # The two files differ in name alone. The comparison of content would rebuild too, so this pins that the context,
    # with what it keeps beside the world, is the key's and not reused.
    it "holds a context per configuration file" do
      contexts = spy_on_contexts
      references(config: "one.yml")
      references(config: "one.yml")
      references(config: "two.yml")

      expect(contexts.size).to eq(2)
    end

    it "answers from the files the configuration names" do
      write("narrow.yml", "paths:\n  - lib/nothing.rb\n")
      write("lib/nothing.rb", "class Nothing\nend\n")

      expect(answer("rigor_symbols", "Target", config: "narrow.yml").fetch("symbols")).to be_empty
      expect(answer("rigor_symbols", "Target").fetch("symbols")).not_to be_empty
      expect(answer("rigor_symbols", "Target", config: "narrow.yml").fetch("symbols")).to be_empty
    end

    it "holds a context per working directory" do
      write("nested/.rigor.yml", "paths:\n  - lib\n")
      write("nested/lib/b.rb", "class Target\n  def go = 1\nend\n")
      contexts = spy_on_contexts
      references
      Dir.chdir("nested") { references }
      references

      expect(contexts.size).to eq(3)
    end
  end

  describe "a call that fails" do
    it "leaves no world held after an internal error" do
      references
      allow(Rigor::Navigation::Listing).to receive(:build).and_raise(TypeError, "boom")
      expect(tool_call("rigor_references", { "target" => "Target#go" }).dig("result", "isError")).to be(true)
      allow(Rigor::Navigation::Listing).to receive(:build).and_call_original
      references

      expect(builds.size).to eq(2)
    end

    # A fatal error the command reports as exit 70 passes through the held world as a raise.
    it "leaves no world held after exit 70" do
      references
      allow(Rigor::Navigation::Listing).to receive(:build).and_raise(SystemStackError, "boom")
      result = tool_call("rigor_references", { "target" => "Target#go" }).fetch("result")
      expect(result.dig("content", 0, "text")).to include("analysis aborted")
      allow(Rigor::Navigation::Listing).to receive(:build).and_call_original
      references

      expect(builds.size).to eq(2)
    end
  end

  it "leaves the other tools answering as a fresh command does" do
    references
    {
      "rigor_check" => [{}, %w[check --format=json --no-stats]],
      "rigor_type_of" => [{ "file" => "lib/a.rb", "line" => 12, "col" => 26 },
                          %w[type-of --format=json -- lib/a.rb:12:26]],
      "rigor_lens" => [{ "files" => ["lib/a.rb"] }, %w[lens --format=json -- lib/a.rb]]
    }.each do |tool, (arguments, argv)|
      write("lib/a.rb", "#{File.read('lib/a.rb')}\nTarget.new.missing_#{tool}\n")
      text = tool_call(tool, arguments).dig("result", "content", 0, "text")

      expect(text).to eq(cli_output(*argv)), tool
      references
    end
  end

  it "builds a world of its own for a command run from a shell" do
    calling[:server] = true
    2.times { cli_output("references", "--format=json", "Target#go") }

    expect(builds.size).to eq(2)
  end
end
