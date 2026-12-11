# frozen_string_literal: true

require "spec_helper"

# Argument-dependent narrowing (ADR-103 WD3, #380). Each handler reads the call's OWN argument literals
# and nothing else — no dataflow, no inference — and answers an upper bound whenever the literals do not
# settle the question.
RSpec.describe Rigor::Effects::Narrowing do
  # The catalogue answer for `source`, taken through the loader rather than the handler directly, so the
  # row's `narrow:` wiring is under test alongside the handler.
  def labels_for(source, owner:, selector:, singleton: false)
    node = Prism.parse(source).value.statements.body.first
    raise ArgumentError, "not a call: #{source}" unless node.is_a?(Prism::CallNode)

    Rigor::Effects::Catalog.default
                           .lookup(owner, selector, singleton: singleton, call_node: node)
                           .labels.to_a
  end

  describe "Kernel#open" do
    def open_labels(source)
      labels_for(source, owner: "Kernel", selector: "open")
    end

    it "reads a literal path" do
      expect(open_labels('open("/etc/hosts")')).to eq(["io.files.read"])
    end

    it "writes a literal path under a write mode" do
      expect(open_labels('open("/tmp/x", "w")')).to eq(["io.files.write"])
    end

    it "reads and writes under an update mode" do
      expect(open_labels('open("/tmp/x", "r+")')).to eq(%w[io.files.read io.files.write])
    end

    # The classic pipe-injection footgun, made visible in the summary.
    it "runs a subprocess for a literal leading pipe" do
      expect(open_labels('open("|ls -l")')).to eq(["io.process"])
    end

    # The part that decides the subsystem is written out even when the rest is computed.
    it "reads the literal head of an interpolated argument" do
      expect(open_labels("open(\"|\#{cmd}\")")).to eq(["io.process"])
    end

    it "answers the parent label when the argument is not a literal" do
      expect(open_labels("open(path)")).to eq(["io"])
    end
  end

  describe "File.open" do
    def file_open_labels(source)
      labels_for(source, owner: "File", selector: "open", singleton: true)
    end

    # An ABSENT mode is not an unknown one: Ruby's default is `"r"`.
    it "reads when no mode is given" do
      expect(file_open_labels("File.open(path)")).to eq(["io.files.read"])
    end

    it "reads under an explicit read mode, ignoring the encoding suffix" do
      expect(file_open_labels('File.open(path, "r:UTF-8")')).to eq(["io.files.read"])
    end

    %w[w a].each do |mode|
      it "writes under mode #{mode.inspect}" do
        expect(file_open_labels(%(File.open(path, "#{mode}")))).to eq(["io.files.write"])
      end
    end

    %w[r+ w+ a+].each do |mode|
      it "reads and writes under mode #{mode.inspect}" do
        expect(file_open_labels(%(File.open(path, "#{mode}")))).to eq(%w[io.files.read io.files.write])
      end
    end

    it "reads the mode from a keyword argument" do
      expect(file_open_labels('File.open(path, mode: "w")')).to eq(["io.files.write"])
    end

    # A computed mode — or an integer flag such as `File::RDWR`, which the scan deliberately does not
    # resolve — answers the subsystem parent rather than guessing a direction.
    it "answers the subsystem parent for a mode it cannot read" do
      expect(file_open_labels("File.open(path, mode)")).to eq(["io.files"])
      expect(file_open_labels("File.open(path, File::RDWR)")).to eq(["io.files"])
    end

    it "narrows Pathname#open through the same handler" do
      expect(labels_for('handle.open("w")', owner: "Pathname", selector: "open")).to eq(["io.files.write"])
    end
  end

  describe "Time.new" do
    def time_new_labels(source)
      labels_for(source, owner: "Time", selector: "new", singleton: true)
    end

    it "reads the clock with no arguments" do
      expect(time_new_labels("Time.new")).to eq(["nondeterministic.time"])
    end

    it "consults nothing when constructed from arguments" do
      expect(time_new_labels("Time.new(2020, 1, 1)")).to eq([])
    end

    # `Time.new(in: "+09:00")` is still now — keyword arguments do not make it a construction.
    it "still reads the clock when only a keyword argument is given" do
      expect(time_new_labels('Time.new(in: "+09:00")')).to eq(["nondeterministic.time"])
    end

    it "leaves Time.now unconditional" do
      expect(labels_for("Time.now", owner: "Time", selector: "now", singleton: true)).to eq(["nondeterministic.time"])
    end
  end

  describe "Random.new" do
    def random_new_labels(source)
      labels_for(source, owner: "Random", selector: "new", singleton: true)
    end

    it "draws platform entropy with no seed" do
      expect(random_new_labels("Random.new")).to eq(["nondeterministic.random"])
    end

    it "is reproducible from the source with a seed" do
      expect(random_new_labels("Random.new(42)")).to eq([])
    end
  end

  describe "URI.open" do
    def uri_open_labels(source)
      labels_for(source, owner: "URI", selector: "open", singleton: true)
    end

    it "speaks HTTP for an http(s) literal" do
      expect(uri_open_labels('URI.open("https://example.com/x")')).to eq(["io.network.http"])
      expect(uri_open_labels('URI.open("http://example.com/x")')).to eq(["io.network.http"])
    end

    it "reads the literal head of an interpolated URL" do
      expect(uri_open_labels("URI.open(\"https://\#{host}/x\")")).to eq(["io.network.http"])
    end

    it "reads the filesystem for a file:// literal or a bare path" do
      expect(uri_open_labels('URI.open("file:///etc/hosts")')).to eq(["io.files.read"])
      expect(uri_open_labels('URI.open("/etc/hosts")')).to eq(["io.files.read"])
    end

    it "answers the parent for a scheme nobody rowed" do
      expect(uri_open_labels('URI.open("ftp://example.com/x")')).to eq(["io"])
    end

    it "answers the parent when the argument is not a literal" do
      expect(uri_open_labels("URI.open(endpoint)")).to eq(["io"])
    end

    it "narrows OpenURI.open_uri through the same handler" do
      expect(labels_for('OpenURI.open_uri("https://example.com")', owner: "OpenURI", selector: "open_uri",
                                                                   singleton: true))
        .to eq(["io.network.http"])
    end
  end

  # Issue #3908 — an absolute path or dir (or `__dir__`) consults neither the CWD nor, when no `~`
  # can reach the call, `$HOME`; anything unproven keeps the row's labels. `__FILE__` settles
  # nothing: it is the path as invoked, relative under common invocations.
  describe "path resolution" do
    def expand_labels(source)
      labels_for(source, owner: "File", selector: "expand_path", singleton: true)
    end

    it "reads neither global for the `File.expand_path(\"../x\", __dir__)` idiom" do
      expect(expand_labels("File.expand_path('x', __dir__)")).to eq([])
      expect(expand_labels("File.expand_path('/x')")).to eq([])
      expect(expand_labels("File.expand_path('x', '/base')")).to eq([])
    end

    it "still reads the CWD for a `__FILE__` dir, which is the path as invoked" do
      expect(expand_labels("File.expand_path('x', __FILE__)")).to eq(["reads-global.cwd"])
      expect(labels_for("File.realpath(__FILE__)", owner: "File", selector: "realpath", singleton: true))
        .to eq(%w[io.files.read reads-global.cwd])
    end

    it "settles an interpolated head, and keeps what the head cannot prove" do
      expect(expand_labels("File.expand_path(\"/\#{x}\")")).to eq([])
      expect(expand_labels("File.expand_path(\"~\#{x}\")")).to eq(%w[reads-global.cwd reads-global.env])
      expect(expand_labels("File.expand_path(\"\#{x}/y\")")).to eq(%w[reads-global.cwd reads-global.env])
    end

    it "reads no `$HOME` through an explicit nil dir" do
      expect(expand_labels("File.expand_path('x', nil)")).to eq(["reads-global.cwd"])
    end

    it "keeps `reads-global.env` when a `~` reaches the call, and `reads-global.cwd` then" do
      expect(expand_labels("File.expand_path('~/x')")).to eq(%w[reads-global.cwd reads-global.env])
      expect(expand_labels("File.expand_path('x', '~/base')")).to eq(%w[reads-global.cwd reads-global.env])
    end

    it "keeps both globals for a computed argument, and only `cwd` for no argument" do
      expect(expand_labels("File.expand_path(name)")).to eq(%w[reads-global.cwd reads-global.env])
      expect(expand_labels("File.expand_path")).to eq(%w[reads-global.cwd])
    end

    it "settles a Pathname receiver only from a literal construction" do
      expect(labels_for('Pathname.new("/x").expand_path', owner: "Pathname", selector: "expand_path")).to eq([])
      expect(labels_for("path.expand_path('~')", owner: "Pathname", selector: "expand_path"))
        .to eq(%w[reads-global.cwd reads-global.env])
      expect(labels_for('Pathname.new("~/x").expand_path', owner: "Pathname", selector: "expand_path"))
        .to eq(%w[reads-global.cwd reads-global.env])
      expect(labels_for("Pathname.new(name).expand_path", owner: "Pathname", selector: "expand_path"))
        .to eq(%w[reads-global.cwd reads-global.env])
    end

    it "keeps `$HOME` for an unproven Pathname receiver, whose path may hold a `~`" do
      expect(labels_for("path.expand_path", owner: "Pathname", selector: "expand_path"))
        .to eq(%w[reads-global.cwd reads-global.env])
    end

    it "keeps the filesystem read of `realpath`, dropping only `cwd` for an absolute path" do
      expect(labels_for("File.realpath('/x')", owner: "File", selector: "realpath", singleton: true))
        .to eq(["io.files.read"])
      expect(labels_for("File.realpath(__dir__)", owner: "File", selector: "realpath", singleton: true))
        .to eq(["io.files.read"])
      expect(labels_for("File.realpath(path)", owner: "File", selector: "realpath", singleton: true))
        .to eq(%w[io.files.read reads-global.cwd])
      expect(labels_for("File.absolute_path('/x')", owner: "File", selector: "absolute_path", singleton: true))
        .to eq([])
      expect(labels_for("File.absolute_path(name)", owner: "File", selector: "absolute_path", singleton: true))
        .to eq(["reads-global.cwd"])
      expect(labels_for("File.absolute_path('~/x')", owner: "File", selector: "absolute_path", singleton: true))
        .to eq(["reads-global.cwd"])
    end
  end

  it "answers nil for a handler it does not implement" do
    expect(described_class.known?("nope")).to be(false)
    expect(described_class.apply("nope", nil)).to be_nil
  end
end
