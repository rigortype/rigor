# frozen_string_literal: true

require "rigor"
require "rigor/analysis/runner"
require "tmpdir"

# Issue #4441 — the evaluation does not enter a branch whose condition it folds, so a call there has no record of its
# receiver. The scan found no class for it, added nothing, and still called the summary exhaustive, although an envelope
# is checked against the body's code, dead code included (ADR-103 WD1). The two live shapes are positions the typer does
# not type; once it does, they gain `io.files.read` and lose the cause.
RSpec.describe "an effect summary over a call in a branch the evaluation folds away" do
  # `[proven labels, causes]` for `Loader#load`.
  def summary(body, signature: nil)
    data = { "paths" => ["lib"], "signature_paths" => ["sig"], "parallel" => { "workers" => 0 }, "effects" => {} }
    configuration = Rigor::Configuration.new(Rigor::Configuration::DEFAULTS.merge(data))
    source = <<~RUBY
      class Other
        def self.go(path) = File.read(path)
      end

      class Time
        def self.slurp(path) = File.read(path)
      end

      class Loader
        OFF = false
        def helper(path) = File.read(path)
        def format(path) = File.read(path)

        def load(path)
          #{body}
        end
      end
    RUBY
    Dir.mktmpdir do |dir|
      Dir.chdir(dir) do
        Dir.mkdir("lib")
        File.write("lib/loader.rb", source)
        Dir.mkdir("sig")
        File.write("sig/other.rbs", signature) if signature
        runner = Rigor::Analysis::Runner.new(configuration: configuration, cache_store: nil)
        guarded_run(runner, ["lib"])
        entry = runner.effect_table["Loader#load"]
        [entry.proven.to_a, entry.causes]
      end
    end
  end

  {
    "a call whose value goes to a local" => ["a = File.new(path).read if OFF\na", ["io.files"], "read"],
    "a call under a Ruby version guard" => ["a = File.new(path).read if RUBY_VERSION < '2.0'\na", ["io.files"], "read"],
    "a call in the other arm" => ["if true\n1\nelse\nFile.new(path).read\nend", ["io.files"], "read"],
    "a call inside a block" => ["[1].each { File.new(path).read if OFF }\n1", ["io.files"], "read"],
    "a call on a project constant" => ["Other.go(path) if OFF\n1", [], "go"],
    "a call on self" => ["self.helper(path) if OFF\n1", [], "helper"],
    "a live call in a return value" => ["return File.new(path).read", ["io.files"], "read"],
    "a live call in a later interpolation" => ["\"\#{path}: \#{File.new(path).read}\"", ["io.files"], "read"],
    "a literal send" => ["send(:helper, path) if OFF\n1", [], "helper"]
  }.each do |shape, (body, proven, selector)|
    it "does not read exhaustive over #{shape}" do
      expect(summary(body)).to eq([proven, [["unevaluated-call", selector]]])
    end
  end

  it "keeps the unresolved-self-call taint for an implicit-self call" do
    expect(summary("helper(path) if OFF\n1")).to eq([[], [%w[unresolved-self-call helper]]])
  end

  # A project method may override what the catalogue describes, and without a record nothing says which one runs.
  {
    "a Kernel call the project overrides" => ["format(path) if OFF\n1", "format"],
    "a live call of a method the project adds to a core class" => ["return Time.slurp(path)", "slurp"]
  }.each do |shape, (body, selector)|
    it "does not read exhaustive over #{shape}, although the catalogue claims it" do
      expect(summary(body)).to eq([[], [["unevaluated-call", selector]]])
    end
  end

  it "does not charge a method for a call that runs under another self" do
    body = "return (class << self; format('%d', 1); end)"

    expect(summary(body).first).to eq([])
  end

  it "stays exhaustive over a call the catalogue claims from a constant receiver" do
    expect(summary("File.read(path) if OFF\n1")).to eq([["io.files.read"], []])
  end

  %w[path.name (path.name) format Time.slurp path.send(:x) Other.go(path.name)].each do |operand|
    it "stays exhaustive over defined?(#{operand}), which calls nothing" do
      expect(summary("defined?(#{operand}) ? 1 : 2")).to eq([[], []])
    end
  end

  %w[path.owner.name [path.owner.name] Other.go(path.owner.name) path.owner::Name].each do |operand|
    it "does not read exhaustive over defined?(#{operand}), which runs path.owner" do
      expect(summary("defined?(#{operand}) ? 1 : 2")).to eq([[], [%w[unevaluated-call owner]]])
    end
  end

  it "keeps a method defined in the operand of defined? out of the enclosing summary" do
    expect(summary("defined?(def inner = File.read('x')) ? 1 : 2")).to eq([[], []])
  end

  it "stays exhaustive over a call its envelope bounds" do
    signature = "class Other\n  %a{rigor:v1:effect io.files}\n  def self.go: (String path) -> String\nend\n"

    expect(summary("return Other.go(path)", signature: signature)).to eq([[], []])
  end

  it "stays exhaustive where the evaluation enters the branch" do
    expect(summary("a = File.new(path).read if path\na")).to eq([%w[io.files io.files.read], []])
  end
end
