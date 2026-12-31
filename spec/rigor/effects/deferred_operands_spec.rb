# frozen_string_literal: true

require "rigor"
require "rigor/analysis/incremental_session"
require "rigor/analysis/runner"
require "tmpdir"

# Issue #4448, ADR-103 WD23 — the operands the typer has no reason to type are typed for the effect collection once the
# file's diagnostics exist. `io.files.read` needs the receiver's class, so it appears only where the call has a record.
RSpec.describe "an effect summary over an operand the typer leaves untyped" do
  def run(source, signature: nil, effects: {})
    files = source.is_a?(Hash) ? source : { "loader.rb" => source }
    data = { "paths" => ["lib"], "signature_paths" => ["sig"], "parallel" => { "workers" => 0 }, "effects" => effects }
    configuration = Rigor::Configuration.new(Rigor::Configuration::DEFAULTS.merge(data))
    Dir.mktmpdir do |dir|
      Dir.chdir(dir) do
        Dir.mkdir("lib")
        files.each { |name, text| File.write("lib/#{name}", text) }
        Dir.mkdir("sig")
        File.write("sig/other.rbs", signature) if signature
        runner = Rigor::Analysis::Runner.new(configuration: configuration, cache_store: nil)
        [runner, guarded_run(runner, ["lib"]).diagnostics]
      end
    end
  end

  # `[proven labels, causes]` for `Loader#load`.
  def summary(body, header: "def load(path)")
    other = "class Other\ndef read = 1\nend\n"
    runner, = run("#{other}class Loader\n#{header}\n#{body}\nend\nend\n")
    entry = runner.effect_table["Loader#load"]
    [entry.proven.to_a, entry.causes]
  end

  read = "File.new(path).read"
  {
    "a return value" => "return #{read}",
    "a return value under a modifier" => "return #{read} if path\n1",
    "a return in a list" => "return 1, #{read}",
    "a return inside a block" => "[1].each { return #{read} }",
    "a return as an operand" => "[path || (return #{read})]",
    "a conditional return value" => "return path ? #{read} : 1",
    "a block in a return value" => "return [path].map { |name| File.new(name).read }",
    "a return value on a local" => "file = File.new(path)\nreturn file.read",
    "a narrowed return value" => "file = path ? File.new(path) : nil\nreturn 1 unless file\nreturn file.read",
    "a return value after a write in the same list" => "return (file = File.new(path)), file.read",
    "a yield argument" => "yield #{read}",
    "a keyword yield argument" => "yield text: #{read}",
    "a yield in a return value" => "return yield(#{read})",
    "a later interpolation" => "\"\#{path}: \#{#{read}}\"",
    "a symbol interpolation" => ":\"a\#{#{read}}\"",
    "a regexp interpolation" => "/a\#{#{read}}/",
    "an array splat" => "[*#{read}]",
    "an argument splat" => "Array(*#{read})",
    "a rescue list splat" => "begin\n1\nrescue *#{read}\n2\nend",
    "a when splat" => "case path\nwhen *#{read} then 1\nend"
  }.each do |shape, body|
    it "holds the effect of a call in #{shape}, and stays exhaustive" do
      expect(summary(body)).to eq([%w[io.files io.files.read], []])
    end
  end

  it "holds the effect of a call in a command interpolation" do
    expect(summary("`cat \#{File.new(path).read}`").first).to eq(%w[io.files io.files.read io.process])
  end

  it "holds the effect of a call in a super argument" do
    expect(summary("super(File.new(path).read)")).to eq([%w[io.files io.files.read], [%w[unresolved-super load]]])
  end

  it "leaves an operand in a branch the typer folds away without a record" do
    expect(summary("return File.new(path).read if false\n1")).to eq([%w[io.files], [%w[unevaluated-call read]]])
  end

  # The scope the operand is first met in is not the one it runs in, or not the only one.
  {
    "a block under a folded branch that assigns the receiver" =>
      "f = File.new(path)\nif false\nf = Other.new\n[1].map { \"\#{path}: \#{f.read}\" }\nend\n1",
    "a block whose call's receiver assigns the local" =>
      "f = File.new(path)\n[f = Other.new].then { \"\#{path}: \#{f.read}\" }",
    "a loop that assigns the local after the operand" =>
      "f = File.new(path)\nwhile path\nyield f.read\nf = Other.new\nend",
    "a local that holds one of two classes" =>
      "f = path ? File.new(path) : Other.new\nyield f.read"
  }.each do |shape, body|
    it "does not hold an effect of the wrong receiver in #{shape}" do
      proven, causes = summary(body)

      expect([proven, causes.include?(%w[unevaluated-call read])]).to eq([%w[io.files], true])
    end
  end

  it "leaves an operand met in too many scopes without a record" do
    body = "f = File.new(path)\nn = 1\nwhile path\nyield f.read\nn = n.to_s\nend"
    expect(summary(body).last).to eq([])

    stub_const("Rigor::Effects::DeferredOperands::SCOPES", 1)
    expect(summary(body).last).to eq([%w[unevaluated-call read]])
  end

  [StandardError, SystemStackError].each do |error|
    it "leaves an operand whose typing raises #{error} without a record, and keeps the file's other summaries" do
      allow_any_instance_of(Rigor::Effects::DeferredOperands).to receive(:quietly).and_raise(error) # rubocop:disable RSpec/AnyInstance
      load = "def load(path) = \"\#{path}: \#{File.new(path).read}\""
      runner, = run("class Loader\n#{load}\ndef ok(path) = File.read(path)\nend")
      table = runner.effect_table

      expect([table["Loader#load"].causes, table["Loader#ok"].proven.to_a])
        .to eq([[%w[unevaluated-call read]], %w[io.files.read]])
    end
  end

  it "leaves an operand without a record when its typing raises in one of its scopes" do
    typings = 0
    quietly = receive(:quietly).and_wrap_original do |original, *args, &block|
      raise StandardError if (typings += 1) == 2

      original.call(*args, &block)
    end
    allow_any_instance_of(Rigor::Effects::DeferredOperands).to quietly # rubocop:disable RSpec/AnyInstance

    expect(summary("f = File.new(path)\nn = 1\nwhile path\nyield f.read\nn = n.to_s\nend").last)
      .to eq([%w[unevaluated-call read]])
  end

  it "does not read a parameter as the type one caller passes" do
    source = <<~RUBY
      class Loader
        def call = show(File.new("x"))

        def show(file)
          "\#{1 + rand}: \#{file.read}"
        end
      end
    RUBY
    entry = run(source).first.effect_table["Loader#show"]

    expect([entry.proven.include?("io.files.read"), entry.causes.map(&:first)]).to eq([false, ["dynamic-receiver"]])
  end

  describe "the diagnostics" do
    let(:source) do
      "class Loader\ndef load(other)\nother = Other.new\nreturn other.go\nend\nend\n"
    end
    let(:signature) { "class Other\n  %a{rigor:v1:return: no-such-type!}\n  def go: () -> String\nend\n" }

    def rows(effects, files = source)
      run(files, signature: signature, effects: effects).last.map { |row| [row.rule, row.message] }
    end

    it "are the same with collection off, for a call only the collection types" do
      expect(rows({})).to eq(rows(false))
    end

    # Each call sees its receiver or argument only when the operands are typed in order, so no other pass observes
    # `pick` under that key. In the second the collection types the first file before the run has a return memo.
    {
      "a call another file makes with another argument" =>
        ["k = 1\nyield((k = 5), pick(k).new('x').read)", "pick(1)\n", "def pick(k) = k == 5 ? File : :b\n"],
      "the first call of the run that infers a return" =>
        ["yield((r = Runs.new), r.pick(5).new('x').read)", "Runs.new.pick(1)\n",
         "class Runs\ndef pick(k) = k == 5 ? File : :b\nend\n"]
    }.each do |shape, (body, other, callee)|
      it "are those of a cold run after an edit to a method only the collection called, in #{shape}" do
        Dir.mktmpdir do |dir|
          root = File.realpath(dir)
          write = lambda do |name, text|
            FileUtils.mkdir_p(File.dirname("#{root}/#{name}"))
            File.write("#{root}/#{name}", text)
          end
          write.call("sig/a.rbs", "class A\n%a{pure}\ndef a: () { (*untyped) -> untyped } -> untyped\nend\n")
          write.call("lib/a.rb", "class A\ndef a\n#{body}\nend\nend\n")
          write.call("lib/b.rb", other)
          write.call("lib/c.rb", callee)
          session = lambda do
            configuration = Rigor::Configuration.new(
              { "paths" => ["#{root}/lib"], "signature_paths" => ["#{root}/sig"], "effects" => {} }
            )
            Rigor::Analysis::IncrementalSession.new(configuration: configuration, paths: ["#{root}/lib"])
          end
          rules = ->(found) { (found.is_a?(Array) ? found : found.diagnostics).map(&:rule) }

          warm = session.call
          expect(rules.call(warm.baseline)).to include("effect.envelope-exceeded")
          write.call("lib/c.rb", callee.sub("File", "Object"))
          expect([rules.call(warm.recheck), rules.call(session.call.baseline)])
            .to all(satisfy { |rows| !rows.include?("effect.envelope-exceeded") })
        end
      end
    end

    it "are the same where a later file makes a call the collection already typed" do
      files = {
        "a.rb" => "class A\ndef go\nreturn Runs.new.run(Other.new)\nend\nend\n",
        "b.rb" => "class B\ndef go\nx = Runs.new.run(Other.new)\nx\nend\nend\n",
        "c.rb" => "class Runs\ndef run(other)\nother.go\nend\nend\n"
      }

      expect(rows(false, files)).to include(["dynamic.rbs-extended.unresolved", anything])
      expect(rows({}, files)).to eq(rows(false, files))
    end
  end
end
