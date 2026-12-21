# frozen_string_literal: true

require "fileutils"
require "json"
require "stringio"
require "tmpdir"

require "rigor/cli"

# Issue #4113 — every CLI surface that reads a project file asks `Analysis::ParseErrorFilter` whether it parsed, so a
# file holding a memo constant `||=`, an operator-write or a def-level `rescue => CONST` (which prism 2.x reports as
# "dynamic constant assignment" and CRuby 4.0 runs) is read as `rigor check` reads it, not as a syntax error.
RSpec.describe "CLI surfaces over a file prism 2.x reports but Ruby 4.0 runs" do
  let(:source) do
    <<~RUBY
      class Memo
        def registry = (REGISTRY ||= {})
        def bump; COUNT += 1; end
        def risky; Integer("x"); rescue => LAST_ERROR; end
      end
    RUBY
  end

  before { skip "prism 1.x reports no dynamic constant assignment for these shapes" if Prism::VERSION.to_i < 2 }

  around do |example|
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, "lib"))
      File.write(File.join(dir, "lib/memo.rb"), source)
      File.write(File.join(dir, ".rigor.yml"), "paths:\n  - lib\ntarget_ruby: \"4.0\"\n")
      Dir.chdir(dir) { example.run }
    end
  end

  def run_cli(*argv)
    out = StringIO.new
    err = StringIO.new
    status = Rigor::CLI.start(argv, out: out, err: err)
    [status, out.string, err.string]
  end

  it "type-of types a position in the file" do
    status, out, err = run_cli("type-of", "lib/memo.rb:2:19")

    expect([status, err]).to eq([0, ""])
    expect(out).to include("type:    {}")
  end

  it "annotate annotates the file" do
    status, out, = run_cli("annotate", "--no-color", "lib/memo.rb")

    expect(status).to eq(0)
    expect(out).to match(/def registry = \(REGISTRY \|\|= \{\}\) +#=> \{\}$/)
  end

  it "trace replays the file" do
    status, out, = run_cli("trace", "--format", "json", "lib/memo.rb")

    expect(status).to eq(0)
    expect(JSON.parse(out)).not_to be_empty
  end

  it "type-scan scans the file" do
    status, out, = run_cli("type-scan", "lib")

    expect(status).to eq(0)
    expect(out).to include("parse errors:      0")
  end

  it "coverage measures the file" do
    status, out, = run_cli("coverage", "lib")

    expect(status).to eq(0)
    expect(out).to include("parse errors:         0")
  end

  it "sig-gen proposes the file's signatures" do
    status, out, = run_cli("sig-gen", "--print", "lib/memo.rb")

    expect(status).to eq(0)
    expect(out).to include("def registry: () -> {}", "def risky: () -> (Integer | nil)")
  end
end
