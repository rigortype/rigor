# frozen_string_literal: true

require "fileutils"
require "tmpdir"

RSpec.describe Rigor::SigGen::ObservationCollector do
  let(:tmpdir) { Dir.mktmpdir }

  after { FileUtils.remove_entry(tmpdir) }

  def write_fixture(rel_path, contents)
    full = File.join(tmpdir, rel_path)
    FileUtils.mkdir_p(File.dirname(full))
    File.write(full, contents)
    full
  end

  def collector(paths:, source_paths: ["lib"])
    config = Rigor::Configuration.new(
      Rigor::Configuration::DEFAULTS.merge(
        "paths" => source_paths.map { |p| File.join(tmpdir, p) },
        "signature_paths" => nil
      ).compact
    )
    described_class.new(configuration: config, paths: paths)
  end

  it "returns an empty hash when no observe paths are given" do
    expect(collector(paths: []).collect).to eq({})
  end

  # Issue #3486 (review) — a locale-tagged sig-gen path must resolve like its UTF-8 spelling:
  # without the normalization the generator and this collector resolved zero files and the
  # command exited 0 over no candidates.
  it "resolves Windows-31J-tagged file and directory paths (#3486)" do
    file = write_fixture("lib/日本.rb", "class Greeter\n  def greet = \"hi\"\nend\n")
    tagged = file.dup.force_encoding("Windows-31J")

    expect(described_class.readable_root?(tagged)).to be(true)
    expect(described_class.readable_root?(File.dirname(file).dup.force_encoding("Windows-31J"))).to be(true)

    config = Rigor::Configuration.new(
      Rigor::Configuration::DEFAULTS.merge(
        "paths" => [File.join(tmpdir, "lib")], "signature_paths" => nil
      ).compact
    )
    candidates = Rigor::SigGen::Generator.new(configuration: config, paths: [tagged]).run
    expect(candidates.map(&:method_name)).to include(:greet)
  end

  # Issue #3486 (round 3) — the instance resolve_paths normalization is load-bearing too:
  # a tagged directory root must be walked as a directory, not returned raw as a file
  # (`File.read` then raises on the transcoded path).
  it "collects observations through a Windows-31J-tagged directory root (#3486)" do
    write_fixture("lib/calc.rb", "class Calc\n  def greet(n); n; end\nend\n")
    spec_file = write_fixture("spec/日本/calc_spec.rb", "calc = Calc.new\ncalc.greet(\"Alice\")\n")
    tagged_dir = File.dirname(spec_file).dup.force_encoding("Windows-31J")

    expect(collector(paths: [tagged_dir]).collect.keys).to contain_exactly(["Calc", :greet])
  end

  # Issue #2869 — the collector releases its run-scoped slots, so the generator's later interface-dispatch install
  # (checked under the memo audit, ADR-129 WD1) does not find the collector's return-memo entries.
  it "leaves no run-scoped slot filled, so an audited run-level install after it passes" do
    write_fixture("lib/calc.rb", "class Calc; def helper(x) = x + 1; def add(a, b) = helper(a) + b; end\n")
    spec = write_fixture("spec/calc_spec.rb", <<~RUBY)
      def build_calc = Calc.new
      def three = 3
      c = build_calc
      c.add(three, 2)
    RUBY

    collector(paths: [spec]).collect
    expect(Rigor::TypingState.current.holding).not_to include(:user_method_return_memo)
    was = Rigor::MemoAudit.enabled?
    Rigor::MemoAudit.enable!
    expect { Rigor::Inference::MethodDispatcher::RbsDispatch.without_interface_dispatch { nil } }.not_to raise_error
  ensure
    Rigor::MemoAudit.disable! unless was
  end

  it "records explicit-receiver call argument types keyed by [class, method]" do
    write_fixture("lib/calc.rb", "class Calc\n  def greet(n); n; end\nend\n")
    spec = write_fixture("spec/calc_spec.rb", <<~RUBY)
      calc = Calc.new
      calc.greet("Alice")
      calc.greet("Bob")
    RUBY

    obs = collector(paths: [spec]).collect

    expect(obs.keys).to contain_exactly(["Calc", :greet])
    expect(obs[["Calc", :greet]].size).to eq(2)
  end

  it "unions different observed types for the same parameter position" do
    write_fixture("lib/calc.rb", "class Calc\n  def m(x); x; end\nend\n")
    spec = write_fixture("spec/calc_spec.rb", <<~RUBY)
      c = Calc.new
      c.m(42)
      c.m("text")
    RUBY

    obs = collector(paths: [spec]).collect
    arg_types = obs[["Calc", :m]].flat_map(&:positional).map(&:erase_to_rbs)

    expect(arg_types).to contain_exactly("42", '"text"')
  end

  # Issue #722 residue 3 — the source pre-index is a second copy of the header walk, so it carried #708 too:
  # `class ::Calc` inside `module MyApp` was pre-indexed as `MyApp::Calc`, and the observe tree's `Calc.new`
  # then typed as no class at all. The failure is SILENT — a missing observation reads exactly like a spec
  # that never called the method — so the control below is the half that discriminates.
  it "pre-indexes a rooted source header at the top level" do
    write_fixture("lib/calc.rb", "module MyApp\n  class ::Calc\n    def m(x); x; end\n  end\nend\n")
    spec = write_fixture("spec/calc_spec.rb", "Calc.new.m(42)\n")

    expect(collector(paths: [spec]).collect.keys).to contain_exactly(["Calc", :m])
  end

  it "still pre-indexes an UNROOTED source header under its enclosing module" do
    write_fixture("lib/calc.rb", "module MyApp\n  class Calc\n    def m(x); x; end\n  end\nend\n")
    spec = write_fixture("spec/calc_spec.rb", "MyApp::Calc.new.m(42)\n")

    expect(collector(paths: [spec]).collect.keys).to contain_exactly(["MyApp::Calc", :m])
  end

  it "skips zero-argument calls" do
    write_fixture("lib/calc.rb", "class Calc\n  def go; 1; end\nend\n")
    spec = write_fixture("spec/calc_spec.rb", "Calc.new.go\n")

    expect(collector(paths: [spec]).collect).to eq({})
  end

  it "skips implicit-self calls (no explicit receiver)" do
    write_fixture("lib/calc.rb", "class Calc\n  def m(x); x; end\nend\n")
    spec = write_fixture("spec/calc_spec.rb", "helper(1)\n")

    expect(collector(paths: [spec]).collect).to eq({})
  end

  it "skips calls whose receiver does not type as a Nominal" do
    spec = write_fixture("spec/calc_spec.rb", "unknown.bar(1)\n")

    expect(collector(paths: [spec]).collect).to eq({})
  end

  it "skips splat / block / forwarding argument shapes (kwargs are now captured)" do
    write_fixture("lib/calc.rb", "class Calc\n  def m(*a); a; end\nend\n")
    spec = write_fixture("spec/calc_spec.rb", <<~RUBY)
      c = Calc.new
      c.m(*[1, 2])
    RUBY

    expect(collector(paths: [spec]).collect).to eq({})
  end

  it "captures keyword arguments into the observation's `keyword` slot" do
    write_fixture("lib/calc.rb", "class Calc\n  def m(key:); key; end\nend\n")
    spec = write_fixture("spec/calc_spec.rb", <<~RUBY)
      c = Calc.new
      c.m(key: 1)
    RUBY

    obs = collector(paths: [spec]).collect

    expect(obs[["Calc", :m]].first.keyword).to eq(key: Rigor::Type::Combinator.constant_of(1))
  end

  it "routes `Class.new(...)` observations under [class, :initialize]" do
    write_fixture("lib/calc.rb", "class Calc\n  def initialize(name); @name = name; end\nend\n")
    spec = write_fixture("spec/calc_spec.rb", "Calc.new(\"hi\")\n")

    obs = collector(paths: [spec]).collect

    expect(obs.keys).to contain_exactly(["Calc", :initialize])
    expect(obs[["Calc", :initialize]].first.positional.first.erase_to_rbs).to eq(%("hi"))
  end

  it "routes `.new` calls with kwargs into the initialize observation" do
    write_fixture("lib/calc.rb", "class Calc\n  def initialize(name:); @name = name; end\nend\n")
    spec = write_fixture("spec/calc_spec.rb", "Calc.new(name: \"hi\")\n")

    obs = collector(paths: [spec]).collect

    expect(obs[["Calc", :initialize]].first.keyword[:name].erase_to_rbs).to eq(%("hi"))
  end

  describe "RSpec-aware bindings (slice 5)" do
    before do
      write_fixture("lib/calc.rb", "class Calc\n  def m(x); x; end\nend\n")
    end

    it "credits `subject.m(x)` to Calc#m when `subject { Calc.new }` is declared" do
      spec = write_fixture("spec/calc_spec.rb", <<~RUBY)
        RSpec.describe Calc do
          subject { Calc.new }
          it "x" do
            subject.m("hello")
          end
        end
      RUBY

      obs = collector(paths: [spec]).collect

      expect(obs[["Calc", :m]].first.positional.first.erase_to_rbs).to eq('"hello"')
    end

    it "credits `let(:other) { Calc.new }; other.m(x)` to Calc#m" do
      spec = write_fixture("spec/calc_spec.rb", <<~RUBY)
        RSpec.describe Calc do
          let(:other) { Calc.new }
          it "x" do
            other.m(42)
          end
        end
      RUBY

      obs = collector(paths: [spec]).collect

      expect(obs[["Calc", :m]].first.positional.first.erase_to_rbs).to eq("42")
    end

    it "resolves `described_class.new.m(x)` against the surrounding `describe Calc`" do
      spec = write_fixture("spec/calc_spec.rb", <<~RUBY)
        RSpec.describe Calc do
          it "x" do
            described_class.new.m(:sym)
          end
        end
      RUBY

      obs = collector(paths: [spec]).collect

      expect(obs[["Calc", :m]].first.positional.first.erase_to_rbs).to eq(":sym")
    end

    it "recognises bare `describe Foo` (no RSpec receiver) as the described class" do
      spec = write_fixture("spec/calc_spec.rb", <<~RUBY)
        describe Calc do
          subject { Calc.new }
          it "x" do
            subject.m(true)
          end
        end
      RUBY

      obs = collector(paths: [spec]).collect

      expect(obs[["Calc", :m]].first.positional.first.erase_to_rbs).to eq("true")
    end

    it "honours named `subject(:foo) { ... }` bindings" do
      spec = write_fixture("spec/calc_spec.rb", <<~RUBY)
        RSpec.describe Calc do
          subject(:foo) { Calc.new }
          it "x" do
            foo.m("ok")
          end
        end
      RUBY

      obs = collector(paths: [spec]).collect

      expect(obs[["Calc", :m]].first.positional.first.erase_to_rbs).to eq('"ok"')
    end
  end

  # Issue #821 — the collector shares the generator's environment gap: built with `libraries:` /
  # `signature_paths:` only, it typed observed arguments against a universe missing the project's gems.
  it "builds the environment from the configuration's dependency-discovery inputs" do
    write_fixture("lib/calc.rb", "class Calc\n  def greet(n); n; end\nend\n")
    spec = write_fixture("spec/calc_spec.rb", "Calc.new.greet(\"Alice\")\n")
    captured = nil
    allow(Rigor::Environment).to receive(:for_project).and_wrap_original do |original, **kwargs|
      captured ||= kwargs
      original.call(**kwargs)
    end

    collector(paths: [spec]).collect

    expect(captured).to include(
      bundler_bundle_path: nil, bundler_auto_detect: true, bundler_lockfile: nil,
      rbs_collection_lockfile: nil, rbs_collection_auto_detect: true
    )
    expect(captured[:source_files]).to eq([spec])
  end
end
