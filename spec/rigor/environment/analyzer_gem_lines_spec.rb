# frozen_string_literal: true

require "rigor/analysis/runner"

# Issue #4110 — a project whose lockfile locks `prism` (or `rbs`) on another major than the copy Rigor runs on is not
# judged against Rigor's own copy of that gem's RBS: receivers in the gem's namespace are left unchecked.
RSpec.describe Rigor::Environment::AnalyzerGemLines do
  def locked(name, version)
    { name => Rigor::Environment::LockfileResolver::LockedGem.new(name: name, version: version, platform: "ruby") }
  end

  describe ".mismatched" do
    let(:running) { { "prism" => "1.9.0", "rbs" => "4.3.0" } }

    it "lists prism when the project locks it on a later major" do
      expect(described_class.mismatched(locked("prism", "2.0.0"), running: running)).to eq(%w[prism])
    end

    it "lists prism when the project locks it on an earlier major than the running one" do
      expect(described_class.mismatched(locked("prism", "1.9.0"), running: running.merge("prism" => "2.3.0")))
        .to eq(%w[prism])
    end

    it "lists rbs when only rbs is on another major" do
      expect(described_class.mismatched(locked("rbs", "3.9.5"), running: running)).to eq(%w[rbs])
    end

    it "lists neither a gem locked on the same major nor one the lockfile does not lock" do
      lock = locked("prism", "1.9.1").merge(locked("json", "2.7.0"))

      expect(described_class.mismatched(lock, running: running)).to eq([])
    end

    # Issue #4166 — prism 1.9 added `Node#find` and dropped `Prism.lex_ripper`, so each side has a copy of its own.
    it "lists prism when the two versions read different bundled copies, in either direction" do
      expect(described_class.mismatched(locked("prism", "1.8.2"), running: running)).to eq(%w[prism])
      expect(described_class.mismatched(locked("prism", "1.9.0"), running: running.merge("prism" => "1.8.2")))
        .to eq(%w[prism])
    end

    it "lists no gem without a bundled copy for another version of the same major" do
      expect(described_class.mismatched(locked("rbs", "4.2.0"), running: running)).to eq([])
    end

    it "lists no gem whose locked version it cannot read" do
      expect(described_class.mismatched(locked("prism", "1.x!"), running: running)).to eq([])
    end
  end

  describe ".gem_for" do
    it "names the gem whose namespace holds the class, and nothing outside it" do
      expect(%w[Prism ::Prism::ParseResult RBS::Buffer PrismX Gem::Specification].map { described_class.gem_for(it) })
        .to eq(["prism", "prism", "rbs", nil, nil])
    end
  end

  describe "a run over a project locking prism" do
    # Every example derives its versions from the prism this process runs on, so they hold on any prism line:
    # `other` is a major the running copy is not on.
    let(:running) { Prism::VERSION }
    let(:other) { "#{Integer(running[/\A\d+/]) + 1}.0.0" }
    let(:prism_calls) do
      <<~RUBY
        require "prism"
        result = Prism.parse("x = 1 # c")
        result.continuable?
        result.attach_comments!
        result.value.location.leading_comments
        result.no_such_prism_method_4110
        result.value.accept(1, 2, 3)
        result.value.location.slice(1)
        Prism.parse(1)
        [result, result.value].sample.no_such_union_method_4110
        result.freeze(1)
        result.value.location.start_line.no_such_integer_method_4110
      RUBY
    end
    let(:control) { ["call.undefined-method", "undefined method `no_such_integer_method_4110' for Integer"] }

    def lockfile(gems)
      specs = gems.map { |name, version| "    #{name} (#{version})\n" }.join
      deps = gems.keys.map { |name| "  #{name}\n" }.join
      "GEM\n  remote: https://rubygems.org/\n  specs:\n#{specs}\nPLATFORMS\n  ruby\n\nDEPENDENCIES\n#{deps}\n" \
        "BUNDLED WITH\n   2.5.3\n"
    end

    # The `[rule, message]` pairs of a run over `files` with `gems` locked. `bundle:` maps a gem directory under
    # the bundle's `ruby/4.0.0/gems/` to the `.rbs` text its `sig/` holds.
    def diagnostics(files, gems, bundle: {})
      Dir.mktmpdir("rigor-4110-") do |dir|
        File.write(File.join(dir, "Gemfile.lock"), lockfile(gems))
        files.each do |path, text|
          FileUtils.mkdir_p(File.dirname(File.join(dir, path)))
          File.write(File.join(dir, path), text)
        end
        bundle.each do |gem_dir, rbs|
          sig = File.join(dir, "vendor", "bundle", "ruby", "4.0.0", "gems", gem_dir, "sig")
          FileUtils.mkdir_p(sig)
          File.write(File.join(sig, "#{gem_dir}.rbs"), rbs)
        end
        Dir.chdir(dir) do
          configuration = Rigor::Configuration.new(
            "paths" => files.keys.select { it.end_with?(".rb") },
            "bundler" => { "lockfile" => "Gemfile.lock", "auto_detect" => true }
          )
          result = guarded_run(Rigor::Analysis::Runner.new(configuration: configuration, cache_store: nil))
          result.diagnostics.reject { |d| d.rule == "rbs.coverage.missing-gem" }.map { [it.rule, it.message] }
        end
      end
    end

    it "reports nothing on a prism receiver when the project is on a later major than Rigor" do
      expect(diagnostics({ "a.rb" => prism_calls }, { "prism" => other })).to eq([control])
    end

    it "reports nothing on a prism receiver when the project is on an earlier major than Rigor" do
      allow(described_class).to receive(:running_versions).and_return("prism" => other, "rbs" => RBS::VERSION)

      expect(diagnostics({ "a.rb" => prism_calls }, { "prism" => running })).to eq([control])
    end

    # Guard: on one release line Rigor's own prism RBS still judges the calls, so the examples above pass because
    # of the mismatch and not because prism receivers are never checked.
    it "still reports a missing method, a wrong arity and an argument type on a prism receiver on the same major" do
      rules = diagnostics({ "a.rb" => prism_calls }, { "prism" => running })

      expect(rules).to include(
        ["call.undefined-method", "undefined method `no_such_prism_method_4110' for Prism::ParseResult"],
        ["call.wrong-arity", "wrong number of arguments to `accept' on Prism::ProgramNode (given 3, expected 1)"],
        ["call.wrong-arity", "wrong number of arguments to `slice' on Prism::Location (given 1, expected 0)"],
        ["call.argument-type-mismatch",
         "argument type mismatch at parameter `source' of `parse' on Prism: expected String, got 1"],
        ["call.undefined-method",
         "undefined method `no_such_union_method_4110' for Prism::ParseResult | Prism::ProgramNode"],
        ["call.wrong-arity", "wrong number of arguments to `freeze' on Prism::ParseResult (given 1, expected 0)"],
        control
      )
    end

    it "leaves Gem, Bundler and Kernel#gem checked against the rbs gem's shims" do
      source = <<~RUBY
        require "rubygems"
        require "bundler"
        Gem::Specification.find_by_name("rake").dependencies
        Bundler.default_lockfile
        gem "minitest"
        1.no_such_integer_method_4110
      RUBY

      expect(diagnostics({ "b.rb" => source }, { "prism" => other })).to eq(
        [["call.undefined-method", "undefined method `no_such_integer_method_4110' for 1"]]
      )
    end

    it "builds a project Prism::Visitor subclass declared in sig/" do
      files = {
        "c.rb" => "class MyVisitor < Prism::Visitor\n  def visit_call_node(node) = super\nend\n" \
                  "MyVisitor.new.visit_call_node\n",
        "sig/my_visitor.rbs" => "class MyVisitor < Prism::Visitor\n  " \
                                "def visit_call_node: (Prism::CallNode) -> void\nend\n"
      }

      expect(diagnostics(files, { "prism" => other })).to eq(
        [["call.wrong-arity", "wrong number of arguments to `visit_call_node' on MyVisitor (given 0, expected 1)"]]
      )
    end

    it "loads a bundled gem's sig/ that names prism types without a warning" do
      files = { "d.rb" => "require \"ast4110\"\nAst4110.new.tree.no_such_prism_method_4110\nAst4110.new.tree(1)\n" }
      bundle = { "ast4110-1.0.0" => "class Ast4110 < Prism::Visitor\n  def tree: () -> Prism::ParseResult\nend\n" }

      expect(diagnostics(files, { "prism" => other, "ast4110" => "1.0.0" }, bundle: bundle)).to eq(
        [["call.wrong-arity", "wrong number of arguments to `tree' on Ast4110 (given 1, expected 0)"]]
      )
    end

    describe "a project class with an ancestor in the prism namespace" do
      # The error node the running prism lacks: 2.0 replaced `MissingNode` by `ErrorRecoveryNode`.
      let(:absent) { Integer(running[/\A\d+/]) >= 2 ? "missing_node" : "error_recovery_node" }
      let(:files) do
        {
          "v.rb" => <<~RUBY,
            require "prism"
            class Counter < Prism::Visitor
              def own(x) = x
              def walk(node)
                visit_#{absent}(node)
                self.visit_#{absent}(node)
              end
            end
            Counter.new.visit_#{absent}(nil)
            Counter.new.visit_call_node(1, 2)
            Counter.new.own
            class Lowerer < Prism::Compiler
              def lower = visit_no_block_parameter_node(nil)
            end
            Lowerer.new.visit_no_block_parameter_node(nil)
            class Builder
              include Prism::DSL
            end
            Builder.new.#{absent}(1)
            class Bare < Prism::Visitor
              def go = visit_missing_node(nil)
            end
            Bare.new.visit_missing_node(nil)
          RUBY
          "sig/v.rbs" => <<~RBS
            class Counter < Prism::Visitor
              def own: (Integer) -> Integer
              def walk: (untyped) -> untyped
            end
            class Lowerer < Prism::Compiler
              def lower: () -> untyped
            end
            class Builder
              include Prism::DSL
            end
          RBS
        }
      end
      # The project's own declared method keeps its arity check.
      let(:own_arity) { ["call.wrong-arity", "wrong number of arguments to `own' on Counter (given 0, expected 1)"] }

      it "reports only the class's own method when the project is on a later major" do
        expect(diagnostics(files, { "prism" => other })).to eq([own_arity])
      end

      it "reports only the class's own method when the project is on an earlier major" do
        allow(described_class).to receive(:running_versions).and_return("prism" => other, "rbs" => RBS::VERSION)

        expect(diagnostics(files, { "prism" => running })).to eq([own_arity])
      end

      # Guard: on one release line the ancestor's RBS still judges the inherited names and signatures.
      it "reports the inherited names and the inherited signature on the same major" do
        expect(diagnostics(files, { "prism" => running })).to include(
          ["call.undefined-method", "undefined method `visit_#{absent}' for Counter"],
          ["call.wrong-arity", "wrong number of arguments to `visit_call_node' on Counter (given 2, expected 1)"],
          ["call.undefined-method", "undefined method `#{absent}' for Builder"],
          own_arity
        )
      end
    end

    describe "per-gem isolation" do
      let(:source) do
        <<~RUBY
          require "prism"
          require "rbs"
          Prism.parse("x").no_such_prism_method_4110
          RBS::Buffer.new(name: "x", content: "").no_such_rbs_method_4110
        RUBY
      end
      let(:prism_typo) { ["call.undefined-method", "undefined method `no_such_prism_method_4110' for Prism::ParseResult"] }
      let(:rbs_typo) { ["call.undefined-method", "undefined method `no_such_rbs_method_4110' for RBS::Buffer"] }
      let(:rbs_other) { "#{Integer(RBS::VERSION[/\A\d+/]) + 1}.0.0" }

      it "still reports an RBS:: typo when only prism is on another major" do
        expect(diagnostics({ "e.rb" => source }, { "prism" => other })).to eq([rbs_typo])
      end

      it "still reports a Prism:: typo when only rbs is on another major" do
        expect(diagnostics({ "e.rb" => source }, { "rbs" => rbs_other })).to eq([prism_typo])
      end
    end
  end
end
