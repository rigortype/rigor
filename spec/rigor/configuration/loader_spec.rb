# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "timeout"

# `Configuration::Loader` is the class-level loader behind `Configuration.load`. `configuration_spec.rb` pins the
# end-to-end loads (`includes:` merging and path resolution, discovery, auto-wiring); the examples here call the
# loader's own entries, over a temporary directory where one needs files, for what that file does not reach: the
# YAML-read errors, the shape `load_with_includes` answers, and the "already listed" test the CLI shares.
RSpec.describe Rigor::Configuration::Loader do
  def write(dir, name, body)
    path = File.join(dir, name)
    File.write(path, body)
    path
  end

  def error_message(&)
    yield
  rescue Rigor::ConfigurationError => e
    e.message
  end

  describe ".load_with_includes" do
    it "answers the raw hash of a file, with `includes:` consumed and paths made absolute" do
      Dir.mktmpdir do |dir|
        path = write(dir, "a.yml", "includes: []\npaths: [lib]\ncore_root: core\ntarget_ruby: '3.4'\n")
        base = File.absolute_path(dir)
        expect(described_class.load_with_includes(path))
          .to eq({ "paths" => [File.join(base, "lib")], "core_root" => File.join(base, "core"),
                   "target_ruby" => "3.4" })
      end
    end

    it "reads an empty file as an empty hash" do
      Dir.mktmpdir do |dir|
        expect(described_class.load_with_includes(write(dir, "empty.yml", ""))).to eq({})
      end
    end

    it "resolves `plugins_io.allowed_paths:` against the file's own directory" do
      Dir.mktmpdir do |dir|
        path = write(dir, "a.yml", "plugins_io:\n  allowed_paths: [shared]\n  network: allowlist\n")
        expect(described_class.load_with_includes(path)["plugins_io"])
          .to eq({ "allowed_paths" => [File.join(File.absolute_path(dir), "shared")], "network" => "allowlist" })
      end
    end

    it "concatenates `dependencies.source_inference:` across an include rather than overriding it" do
      Dir.mktmpdir do |dir|
        write(dir, "base.yml", "dependencies:\n  source_inference:\n    - {gem: rack, mode: full}\n")
        path = write(dir, "top.yml",
                     "includes: [base.yml]\ndependencies:\n  source_inference:\n    - {gem: faraday, mode: full}\n")
        entries = described_class.load_with_includes(path).dig("dependencies", "source_inference")
        expect(entries.map { |entry| entry["gem"] }).to eq(%w[rack faraday])
      end
    end

    it "applies sibling includes in declaration order, then the including file's own keys over both" do
      Dir.mktmpdir do |dir|
        write(dir, "a.yml", "paths: [from-a]\ntarget_ruby: '3.1'\ncore_root: core-a\n")
        write(dir, "b.yml", "paths: [from-b]\ntarget_ruby: '3.2'\n")
        path = write(dir, "top.yml", "includes: [a.yml, b.yml]\ncore_root: core-top\n")
        base = File.absolute_path(dir)
        expect(described_class.load_with_includes(path))
          .to eq({ "paths" => [File.join(base, "from-b")], "target_ruby" => "3.2",
                   "core_root" => File.join(base, "core-top") })
      end
    end

    it "lets the including file's scalar win and merges nested hashes key by key" do
      Dir.mktmpdir do |dir|
        write(dir, "base.yml", "cache: {path: base-cache, max_bytes: 10}\ntarget_ruby: '3.3'\n")
        path = write(dir, "top.yml", "includes: [base.yml]\ncache: {path: top-cache}\n")
        expect(described_class.load_with_includes(path))
          .to eq({ "cache" => { "path" => "top-cache", "max_bytes" => 10 }, "target_ruby" => "3.3" })
      end
    end

    it "rejects a file that is not a YAML mapping, naming its absolute path" do
      Dir.mktmpdir do |dir|
        path = write(dir, "list.yml", "- 1\n- 2\n")
        expect(error_message { described_class.load_with_includes(path) })
          .to eq("config file must be a YAML mapping: #{File.absolute_path(path)}")
      end
    end

    it "renders a YAML syntax error as `path:line:column: not valid YAML: ...`" do
      Dir.mktmpdir do |dir|
        path = write(dir, "bad.yml", "a: [unclosed\n")
        expect(error_message { described_class.load_with_includes(path) })
          .to match(/\A#{Regexp.escape(File.absolute_path(path))}:1:\d+: not valid YAML: did not find expected/)
      end
    end

    it "rejects an include chain that loops back, and an include that is missing" do
      Dir.mktmpdir do |dir|
        one = write(dir, "one.yml", "includes: [two.yml]\n")
        write(dir, "two.yml", "includes: [one.yml]\n")
        expect(error_message { described_class.load_with_includes(one) })
          .to eq("circular include: #{File.absolute_path(one)}")
        missing = write(dir, "missing.yml", "includes: [nope.yml]\n")
        expect(error_message { described_class.load_with_includes(missing) })
          .to eq("include not found: \"nope.yml\" (referenced from #{File.dirname(File.absolute_path(missing))})")
      end
    end

    # #3432 — an include that is a directory or unreadable is the usage error `--config` gives for the same file,
    # naming the include and where it is referenced, not an `Errno` out of the YAML read.
    it "rejects an include that is a directory or unreadable, naming it and where it is referenced" do
      Dir.mktmpdir do |dir|
        Dir.mkdir(File.join(dir, "adir"))
        locked = write(dir, "locked.yml", "paths: []\n")
        allow(File).to receive(:readable?).and_call_original
        allow(File).to receive(:readable?).with(File.absolute_path(locked)).and_return(false)
        base = File.dirname(File.absolute_path(locked))

        expect(error_message { described_class.load_with_includes(write(dir, "d.yml", "includes: [adir]\n")) })
          .to eq("include is a directory: \"adir\" (referenced from #{base})")
        expect(error_message { described_class.load_with_includes(write(dir, "r.yml", "includes: [locked.yml]\n")) })
          .to eq("include not readable: \"locked.yml\" (referenced from #{base})")
      end
    end

    # #3432 — an include carrying a NUL is refused like a `--config` carrying one, before the path is made absolute.
    it "rejects an include carrying a NUL byte" do
      Dir.mktmpdir do |dir|
        path = write(dir, "nul.yml", "includes: [\"a\\0b\"]\n")
        expect(error_message { described_class.load_with_includes(path) })
          .to eq("include not found: \"a\\u0000b\" (referenced from #{File.dirname(File.absolute_path(path))})")
      end
    end

    # #3432 — the read itself reports a directory or an unreadable file in `--config`'s words, which also covers a
    # file whose mode changes between a check and the read.
    it "reports a directory or an unreadable file met at the read as a usage error" do
      Dir.mktmpdir do |dir|
        locked = File.absolute_path(write(dir, "locked.yml", "paths: []\n"))
        allow(YAML).to receive(:safe_load_file).and_call_original
        allow(YAML).to receive(:safe_load_file).with(locked, aliases: false).and_raise(Errno::EACCES, locked)

        expect(error_message { described_class.read_yaml(dir) }).to eq("config path is a directory: #{dir}")
        expect(error_message { described_class.read_yaml(locked) }).to eq("config file not readable: #{locked}")
      end
    end

    # #3432 — Psych raises these without a position, so the message names the file only.
    it "rejects a YAML alias and a value `safe_load` refuses, naming the file" do
      Dir.mktmpdir do |dir|
        {
          "alias.yml" => ["a: &x 1\nb: *x\n", "YAML aliases are not allowed in a Rigor configuration"],
          "undefined.yml" => ["b: *x\n", "YAML aliases are not allowed in a Rigor configuration"],
          "tag.yml" => ["x: !ruby/object:Object {}\n",
                        "YAML value not allowed in a Rigor configuration: Tried to load unspecified class: Object"],
          "symbol.yml" => ["x: :sym\n",
                           "YAML value not allowed in a Rigor configuration: Tried to load unspecified class: Symbol"]
        }.each do |name, (body, message)|
          path = File.absolute_path(write(dir, name, body))
          expect(error_message { described_class.load_with_includes(path) }).to eq("#{path}: #{message}"), name
        end
      end
    end
  end

  # #3432 option B — under `rigor mcp` stdin is the JSON-RPC channel, so every configuration file read inside
  # `regular_files_only` must be a regular file. Outside it (the CLI) a device or a pipe is read as asked.
  describe ".regular_files_only" do
    it "reads /dev/null as an empty configuration outside the block" do
      expect(described_class.load_with_includes(File::NULL)).to eq({})
    end

    it "refuses a configuration file or an include that is not a regular file inside the block" do
      Dir.mktmpdir do |dir|
        including = write(dir, "including.yml", "includes: [#{File::NULL}]\n")
        refusal = "config path is not a regular file: #{File::NULL} (rigor mcp reads only regular files)"

        described_class.regular_files_only do
          expect(error_message { described_class.load_with_includes(File::NULL) }).to eq(refusal)
          expect(error_message { described_class.load_with_includes(including) }).to eq(refusal)
        end
      end
    end

    # The type is checked on the open descriptor, so a path that passed some earlier check and is then swapped for a
    # FIFO is refused at the read rather than blocking the server. The FIFO has no writer; the open is non-blocking.
    it "refuses a FIFO met at the read inside the block, and names a directory as one" do
      Dir.mktmpdir do |dir|
        fifo = File.join(dir, "swapped.yml")
        File.mkfifo(fifo)

        message = Timeout.timeout(10) do
          described_class.regular_files_only { error_message { described_class.read_yaml(fifo) } }
        end
        expect(message).to eq("config path is not a regular file: #{fifo} (rigor mcp reads only regular files)")
        expect(described_class.regular_files_only { error_message { described_class.read_yaml(dir) } })
          .to eq("config path is a directory: #{dir}")
      end
    end

    # A pipe a writer holds open (`/dev/stdin` under `rigor mcp`) has no EOF to return, so a read before the type
    # check would block and consume the writer's bytes. The writer here is the spec's own read-write open of the FIFO.
    it "refuses a FIFO a writer holds open, without reading it" do
      Dir.mktmpdir do |dir|
        fifo = File.join(dir, "held.yml")
        File.mkfifo(fifo)
        File.open(fifo, File::RDWR) do |writer|
          writer.write("paths: []\n")
          message = Timeout.timeout(10) do
            described_class.regular_files_only { error_message { described_class.read_yaml(fifo) } }
          end

          expect(message).to eq("config path is not a regular file: #{fifo} (rigor mcp reads only regular files)")
          expect(writer.read_nonblock(64)).to eq("paths: []\n")
        end
      end
    end

    # Guard, not a pin: libyaml handles the BOM and the encoding of the binary read, and no line of the
    # restricted read carries it. It keeps the restricted read at parity with `safe_load_file`.
    it "reads a UTF-8 file with a BOM inside the block, as safe_load_file does" do
      Dir.mktmpdir do |dir|
        path = File.absolute_path(write(dir, "bom.yml", "\uFEFFname: é\n"))
        expect(described_class.regular_files_only { described_class.read_yaml(path) }).to eq({ "name" => "é" })
      end
    end

    # Two blocks that overlap and end out of order (A enters, B enters, A ends, B ends) leave the restriction on
    # while B runs and off once both have ended.
    it "stays on until every overlapping block has ended, whatever order they end in" do
      a_entered = Queue.new
      a_release = Queue.new
      b_entered = Queue.new
      b_release = Queue.new
      a = Thread.new { described_class.regular_files_only { a_release.pop if a_entered << true } }
      a_entered.pop
      b = Thread.new { described_class.regular_files_only { b_release.pop if b_entered << true } }
      b_entered.pop

      a_release << true
      a.join
      expect(described_class.regular_files_only?).to be(true)
      b_release << true
      b.join
      expect(described_class.regular_files_only?).to be(false)
    end

    it "still reads a regular file inside the block, and ends with the block even when it raises" do
      Dir.mktmpdir do |dir|
        path = write(dir, "ok.yml", "paths: []\n")
        described_class.regular_files_only do
          expect(described_class.load_with_includes(path)).to eq({ "paths" => [] })
        end
        expect { described_class.regular_files_only { raise Rigor::ConfigurationError, "x" } }
          .to raise_error(Rigor::ConfigurationError)
        expect(described_class.regular_files_only?).to be(false)
      end
    end
  end

  describe ".resolve_plugins_io_paths!" do
    it "replaces the section on the hash it is given and leaves the original section unmodified" do
      section = { "allowed_paths" => ["x"], "network" => "allowlist" }
      out = { "plugins_io" => section }
      described_class.resolve_plugins_io_paths!(out, "/base")
      expect(out["plugins_io"]).to eq({ "allowed_paths" => ["/base/x"], "network" => "allowlist" })
      expect(section).to eq({ "allowed_paths" => ["x"], "network" => "allowlist" })
    end
  end

  describe ".discover" do
    it "answers the first present candidate in `.rigor.yml`, `.rigor.dist.yml` order, or nil" do
      Dir.mktmpdir do |dir|
        Dir.chdir(dir) do
          expect(described_class.discover).to be_nil
          File.write(".rigor.dist.yml", "")
          expect(described_class.discover).to eq(".rigor.dist.yml")
          File.write(".rigor.yml", "")
          expect(described_class.discover).to eq(".rigor.yml")
        end
      end
    end

    # #3432 — a candidate that is a directory is the usage error an explicit `--config=<dir>` is, not a skip to the
    # next candidate.
    it "rejects a discovered candidate that is a directory" do
      Dir.mktmpdir do |dir|
        Dir.chdir(dir) do
          File.write(".rigor.dist.yml", "")
          Dir.mkdir(".rigor.yml")
          expect(error_message { described_class.discover }).to eq("config path is a directory: .rigor.yml")
        end
      end
    end
  end

  describe ".rbs_inline_plugin_entry?" do
    it "recognises the gem name and the manifest id, whichever key spelling the Hash uses" do
      expect(described_class.rbs_inline_plugin_entry?("rigor-rbs-inline")).to be(true)
      expect(described_class.rbs_inline_plugin_entry?({ "gem" => "rigor-rbs-inline" })).to be(true)
      expect(described_class.rbs_inline_plugin_entry?({ gem: "rigor-rbs-inline" })).to be(true)
      expect(described_class.rbs_inline_plugin_entry?({ "id" => "rbs-inline" })).to be(true)
      expect(described_class.rbs_inline_plugin_entry?({ id: "rbs-inline" })).to be(true)
    end

    it "does not recognise another plugin or another entry shape" do
      expect(described_class.rbs_inline_plugin_entry?("rigor-rails")).to be(false)
      expect(described_class.rbs_inline_plugin_entry?({ "gem" => "rigor-rails", "id" => "rails" })).to be(false)
      expect(described_class.rbs_inline_plugin_entry?(nil)).to be(false)
      expect(described_class.rbs_inline_plugin_entry?(%w[rigor-rbs-inline])).to be(false)
    end
  end

  describe ".autowire_default_plugins" do
    let(:appended) do
      { "gem" => "rigor-rbs-inline", "id" => "rbs-inline", "config" => { "require_magic_comment" => false } }
    end

    it "appends the plugin, in the annotation-gated mode, when the library resolves and no entry lists it",
       :rbs_inline_autowire do
      allow(Rigor::Configuration).to receive(:rbs_inline_library_resolvable?).and_return(true)
      data = { "plugins" => ["rigor-rails"], "paths" => ["lib"] }
      expect(described_class.autowire_default_plugins(data)).to eq({ "plugins" => ["rigor-rails", appended],
                                                                     "paths" => ["lib"] })
      expect(data["plugins"]).to eq(["rigor-rails"])
    end

    it "asks the probe through `Configuration`, so a stub there reaches the gate", :rbs_inline_autowire do
      allow(Rigor::Configuration).to receive(:rbs_inline_library_resolvable?).and_return(false)
      data = { "plugins" => [] }
      expect(described_class.autowire_default_plugins(data)).to equal(data)
    end

    it "returns the data untouched when an entry already lists the plugin", :rbs_inline_autowire do
      allow(Rigor::Configuration).to receive(:rbs_inline_library_resolvable?).and_return(true)
      data = { "plugins" => [{ "id" => "rbs-inline", "enabled" => false }] }
      expect(described_class.autowire_default_plugins(data)).to equal(data)
    end
  end

  describe "the `Configuration` delegates" do
    it "answer what the loader answers" do
      Dir.mktmpdir do |dir|
        path = write(dir, "a.yml", "paths: [lib]\n")
        expect(Rigor::Configuration.load_with_includes(path)).to eq(described_class.load_with_includes(path))
        expect(Rigor::Configuration.load(path).paths).to eq([File.join(File.absolute_path(dir), "lib")])
      end
      expect(Rigor::Configuration.rbs_inline_plugin_entry?("rigor-rbs-inline")).to be(true)
    end

    it "keeps the auto-wiring names on `Configuration`" do
      expect(Rigor::Configuration::AUTOWIRED_RBS_INLINE_GEM).to equal(described_class::AUTOWIRED_RBS_INLINE_GEM)
      expect(Rigor::Configuration::AUTOWIRED_RBS_INLINE_ID).to equal(described_class::AUTOWIRED_RBS_INLINE_ID)
    end
  end
end
