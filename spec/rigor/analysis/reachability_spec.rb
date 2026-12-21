# frozen_string_literal: true

require "spec_helper"
require "rigor/analysis/reachability/scan"
require "rigor/analysis/reachability/graph"
require "rigor/analysis/reachability/signature_scan"

# ADR-102 — the reachability report's reference index and mark-and-sweep.
#
# The #345 measurement found the typing path loses references in five distinct ways, and a report built on a
# lossy index reports live code as dead. Every one of those losses has a fixture here, each paired with a
# must-still-be-found case: a report that finds nothing would pass a suite of decline assertions alone.
RSpec.describe Rigor::Analysis::Reachability do
  # Builds a graph from `{path => source}` and returns the candidate FQNs.
  def candidates(files, roots: [])
    decls = []
    refs = []
    files.each do |path, source|
      result = Rigor::Analysis::Reachability::Scan.call(path: path, source: source)
      raise "fixture #{path} did not parse" if result.nil?

      decls.concat(result.declarations)
      refs.concat(result.references)
    end
    Rigor::Analysis::Reachability::Graph.new(declarations: decls, references: refs,
                                             root_fqns: roots).report.candidates.map(&:fqn)
  end

  describe "the index finds references the typing path loses (#345)" do
    it "sees a bare cross-file reference" do
      found = candidates({ "lib/a.rb" => "class Root\n  def go = Target.new\nend\n",
                           "lib/b.rb" => "class Target\nend\n" }, roots: ["Root"])
      expect(found).not_to include("Target")
    end

    # The case that separates real constant resolution from grep: `A::B::C` written as bare `C` inside `A::B`.
    it "resolves a nesting-relative reference to its fully-qualified declaration" do
      found = candidates({ "lib/a.rb" => <<~RUBY }, roots: ["A::B::Caller"])
        module A
          module B
            class C
            end
            class Caller
              def go = C.new
            end
          end
        end
      RUBY
      expect(found).not_to include("A::B::C")
    end

    it "sees a reference in a parameter-default expression" do
      found = candidates({ "lib/a.rb" => "class Root\n  def go(x = Target)\n    x\n  end\nend\n",
                           "lib/b.rb" => "class Target\nend\n" }, roots: ["Root"])
      expect(found).not_to include("Target")
    end

    it "sees a reference inside a lambda body that is a constant's rvalue" do
      found = candidates({ "lib/a.rb" => "class Root\n  BUILDER = -> { Target.new }\nend\n",
                           "lib/b.rb" => "class Target\nend\n" }, roots: ["Root"])
      expect(found).not_to include("Target")
    end

    it "sees a superclass position as a reference" do
      found = candidates({ "lib/a.rb" => "class Root < Base\nend\n",
                           "lib/b.rb" => "class Base\nend\n" }, roots: ["Root"])
      expect(found).not_to include("Base")
    end

    # A `ConstantPathNode`'s intermediate segments are not references in their own right — the leaf is the
    # reference. Recording each segment produced 22 spurious candidates in the #345 probe; NOT recording them
    # would instead report every namespace module as unused, which is what the namespace bucket handles.
    it "counts the leaf as the reference and buckets the namespaces it passes through" do
      decls = []
      refs = []
      { "lib/a.rb" => "class Root\n  def go = A::B::Leaf.new\nend\n",
        "lib/b.rb" => "module A\n  module B\n    class Leaf\n    end\n  end\nend\n" }.each do |path, source|
        result = Rigor::Analysis::Reachability::Scan.call(path: path, source: source)
        decls.concat(result.declarations)
        refs.concat(result.references)
      end
      report = Rigor::Analysis::Reachability::Graph.new(declarations: decls, references: refs,
                                                        root_fqns: ["Root"]).report

      expect(report.candidates.map(&:fqn)).to be_empty
      expect(report.namespaces).to eq(2) # A and A::B wrap live code; neither is a finding
    end

    # ... but a namespace whose entire contents are dead IS a finding, and is not explained away.
    it "still reports a namespace whose contents are all unreachable" do
      found = candidates({ "lib/a.rb" => "class Root\nend\n",
                           "lib/b.rb" => "module Dead\n  class Inner\n  end\nend\n" }, roots: ["Root"])
      expect(found).to include("Dead", "Dead::Inner")
    end
  end

  # The controls. Without these the suite above passes for a report that simply never fires.
  describe "the report still fires" do
    it "reports a declaration nothing references" do
      expect(candidates({ "lib/a.rb" => "class Root\nend\n", "lib/b.rb" => "class Orphan\nend\n" },
                        roots: ["Root"])).to include("Orphan")
    end

    # Mark-and-sweep, not reference counting: each of these has a reference, and both are still dead.
    it "reports a cluster of mutually-referencing dead classes" do
      dead = "class DeadA\n  def go = DeadB.new\nend\n" \
             "class DeadB\n  def go = DeadA.new\nend\n"
      found = candidates({ "lib/a.rb" => "class Root\nend\n", "lib/b.rb" => dead }, roots: ["Root"])
      expect(found).to include("DeadA", "DeadB")
    end
  end

  describe "roles (WD8)" do
    it "classifies a file's role from its path" do
      expect(Rigor::Analysis::Reachability::Scan.role_for("spec/foo_spec.rb")).to eq(:test)
      expect(Rigor::Analysis::Reachability::Scan.role_for("test/foo_test.rb")).to eq(:test)
      expect(Rigor::Analysis::Reachability::Scan.role_for("lib/tasks/thing.rake")).to eq(:task)
      expect(Rigor::Analysis::Reachability::Scan.role_for("config/initializers/x.rb")).to eq(:config)
      expect(Rigor::Analysis::Reachability::Scan.role_for("lib/app/thing.rb")).to eq(:production)
    end

    # #1751 — end-to-end trees are test code; tooling trees and same-named namespace dirs are not.
    it "reads end-to-end trees as test and leaves tooling and nested namespace directories alone" do
      role = ->(path) { Rigor::Analysis::Reachability::Scan.role_for(path) }
      expect(%w[qa/qa/page/login.rb e2e/support/helper.rb features/step_definitions/a.rb ./qa/x.rb].map(&role))
        .to all(eq(:test))
      expect(%w[rubocop/cop/a.rb keeps/k.rb tooling/t.rb scripts/s.rb metrics_server/m.rb
                app/models/features/flag.rb lib/qa/runner.rb].map(&role)).to all(eq(:production))
    end

    # The CLI hands the scan ABSOLUTE paths, so the role must be decided against the project root: a rule
    # anchored on the absolute path never fires for qa/, and an unanchored one fires on any directory above
    # the project (a checkout under ~/src/test/myapp).
    it "decides the role from the path relative to the project root" do
      scan = lambda do |root, rel|
        Rigor::Analysis::Reachability::Scan.call(path: "#{root}/#{rel}", source: "class A\n  B.new\nend\n", root: root)
                                           .references.first.role
      end
      expect(scan.call("/home/me/proj", "qa/page.rb")).to eq(:test)
      expect(scan.call("/home/me/proj", "e2e/x.rb")).to eq(:test)
      expect(scan.call("/home/me/proj", "spec/x_spec.rb")).to eq(:test)
      expect(scan.call("/home/me/proj", "lib/a.rb")).to eq(:production)
      expect(scan.call("/home/me/test/proj", "lib/a.rb")).to eq(:production)
      expect(scan.call("/home/me/spec/proj", "config/a.rb")).to eq(:config)
      expect(scan.call("/home/me/qa/proj", "lib/a.rb")).to eq(:production)
    end

    # Reachable only from test code is its own answer — neither a candidate nor silently "used".
    it "separates a test-only reachable declaration from both buckets" do
      decls = []
      refs = []
      { "lib/a.rb" => "class Root\nend\n",
        "lib/b.rb" => "class TestOnly\nend\n",
        "spec/b_spec.rb" => "TestOnly.new\n" }.each do |path, source|
        result = Rigor::Analysis::Reachability::Scan.call(path: path, source: source)
        decls.concat(result.declarations)
        refs.concat(result.references)
      end
      report = Rigor::Analysis::Reachability::Graph.new(declarations: decls, references: refs,
                                                        root_fqns: ["Root"]).report

      expect(report.candidates.map(&:fqn)).not_to include("TestOnly")
      expect(report.test_only.map(&:fqn)).to eq(["TestOnly"])
    end
  end

  describe "ownership (WD6)" do
    # Reopening a gem or stdlib class registers it as a project declaration; three of redmine's artifacts came
    # from one initializer doing exactly this.
    it "never reports a declaration the foreign predicate claims" do
      result = Rigor::Analysis::Reachability::Scan.call(path: "config/initializers/patches.rb",
                                                        source: "module RBS\n  class Location\n  end\nend\n")
      report = Rigor::Analysis::Reachability::Graph.new(
        declarations: result.declarations, references: result.references,
        foreign: ->(fqn) { fqn.start_with?("RBS") }
      ).report
      expect(report.candidates).to be_empty
      expect(report.declared).to be_zero
    end
  end

  describe "a reference to a member is a reference to its owner" do
    # `Scope::DiscoveryIndex::EMPTY` reads a constant inside a class. The leaf is not a declaration, so without
    # peeling the trailing segment the reference resolves to nothing and the owner reads as unused — which is
    # exactly what this report did to `Rigor::Scope::DiscoveryIndex` on its first run against Rigor's own lib.
    it "resolves a reference to a constant nested inside a class" do
      found = candidates({ "lib/a.rb" => "class Root\n  def go = Holder::EMPTY\nend\n",
                           "lib/b.rb" => "class Holder\n  EMPTY = 1\nend\n" }, roots: ["Root"])
      expect(found).not_to include("Holder")
    end
  end

  # ADR-102 WD4 — a constant reachable by a mechanism this reading cannot follow is reported as undecidable,
  # never folded into "unused" and never silently treated as used.
  describe "the cannot-decide tier (WD4)" do
    def report_for(files, roots: [], dynamic: [])
      decls = []
      refs = []
      dyn = dynamic.dup
      ancestries = []
      aliases = []
      files.each do |path, source|
        result = Rigor::Analysis::Reachability::Scan.call(path: path, source: source)
        decls.concat(result.declarations)
        refs.concat(result.references)
        dyn.concat(result.dynamic_uses)
        ancestries.concat(result.ancestries)
        aliases.concat(result.aliases)
      end
      Rigor::Analysis::Reachability::Graph.new(declarations: decls, references: refs, dynamic_uses: dyn,
                                               ancestries: ancestries, aliases: aliases, root_fqns: roots).report
    end

    # What `CLI::UnusedCommand#template_mentions` contributes for a name found in a `.yml` / `.json` /
    # template: a prefix with no exact name, which is what makes it evidence rather than a reference.
    def dynamic_mention(fqn, file)
      Rigor::Analysis::Reachability::Scan::DynamicUse.new(
        name: nil, prefix: fqn, site: nil, reason: "named as a string in #{file}", path: file, line: 1,
        scope: :exact
      )
    end

    # The case that proves the tier is not a blanket namespace poison: Rigor knows the argument's shape, so a
    # literal names the exact constant and is as good as a written reference.
    it "resolves a literal-argument constantize to the named constant and marks it reachable" do
      report = report_for({ "lib/a.rb" => %(class Root\n  def go = "Target".constantize\nend\n),
                            "lib/b.rb" => "class Target\nend\n" }, roots: ["Root"])
      expect(report.candidates.map(&:fqn)).not_to include("Target")
      expect(report.undecidable.map(&:fqn)).not_to include("Target")
    end

    it "resolves a literal const_get argument the same way" do
      report = report_for({ "lib/a.rb" => %(class Root\n  def go = Object.const_get("Target")\nend\n),
                            "lib/b.rb" => "class Target\nend\n" }, roots: ["Root"])
      expect(report.candidates.map(&:fqn)).to be_empty
    end

    it "demotes a namespace an interpolated constantize can reach, with a reason" do
      report = report_for({ "lib/a.rb" => %(class Root\n  def go(k) = "H::\#{k}".constantize\nend\n),
                            "lib/b.rb" => "module H\n  class Alpha\n  end\nend\n" }, roots: ["Root"])
      expect(report.candidates.map(&:fqn)).to be_empty
      expect(report.undecidable.map(&:fqn)).to include("H", "H::Alpha")
      expect(report.undecidable.first.reason).to include("interpolated string")
    end

    # #370 — the tier contract says a data-file mention "MUST demote to this tier", and the sweep asked
    # only about the UNREACHED, so a declaration a spec references and a scheduler config names kept its
    # evidence discarded and landed under "live test, dead production path". That heading is an assertion
    # about production; a `config/recurring.yml` entry is evidence against it.
    it "demotes a test-only declaration that a data file also names" do
      report = report_for(
        { "app/jobs/reminder_job.rb" => "class ReminderJob\nend\n",
          "spec/jobs/reminder_job_spec.rb" => "ReminderJob\n" },
        dynamic: [dynamic_mention("ReminderJob", "config/recurring.yml")]
      )

      expect(report.test_only.map(&:fqn)).not_to include("ReminderJob")
      row = report.undecidable.find { |u| u.fqn == "ReminderJob" }
      expect(row).not_to be_nil
      expect(row.reason).to include("config/recurring.yml")
    end

    # The control, and the reason the example above is not merely "the tier swallowed a row": the SAME
    # declaration with no data-file mention still reports as test-only, which is the answer that section
    # exists to give.
    it "keeps a test-only declaration with no data-file mention in the test-only section" do
      report = report_for(
        { "app/jobs/reminder_job.rb" => "class ReminderJob\nend\n",
          "spec/jobs/reminder_job_spec.rb" => "ReminderJob\n" }
      )

      expect(report.test_only.map(&:fqn)).to eq(["ReminderJob"])
      expect(report.undecidable).to be_empty
    end

    # #370 — the two kinds of weak evidence are not the same shape, and conflating them is what made the
    # fix above dangerous before this. An interpolated `constantize` can CONSTRUCT any name under its
    # literal head, so it taints descendants; a data file merely CONTAINS a name, which says nothing about
    # that name's children. Read as a namespace taint, one Afrikaans word ("Administrasie" contains
    # "Admin") demoted 18 unrelated `Admin::*` rows on Mastodon, and the word "Redmine" in a YAML file
    # demoted 47 `Redmine::*` rows out of `candidates`.
    it "taints only the named declaration for a data-file mention, not its children" do
      report = report_for(
        { "app/admin.rb" => "module Admin\nend\n",
          "app/admin/policy.rb" => "module Admin\n  class Policy\n  end\nend\n" },
        dynamic: [dynamic_mention("Admin", "config/locales/af.yml")]
      )

      expect(report.undecidable.map(&:fqn)).to eq(["Admin"])
      expect(report.candidates.map(&:fqn)).to include("Admin::Policy")
    end

    # The control for the rule above: an interpolated site keeps tainting the whole namespace, because it
    # can genuinely build any of those names.
    it "still taints descendants for an interpolated constantize" do
      report = report_for({ "lib/a.rb" => %(class Root\n  def go(k) = "Admin::\#{k}".constantize\nend\n),
                            "lib/b.rb" => "module Admin\n  class Policy\n  end\nend\n" }, roots: ["Root"])

      expect(report.undecidable.map(&:fqn)).to include("Admin", "Admin::Policy")
    end

    # An unbounded site taints nothing rather than everything: poisoning the whole project would empty the
    # report and teach the reader the tier means nothing.
    it "does not let an unbounded dynamic site poison the whole project" do
      report = report_for({ "lib/a.rb" => "class Root\n  def go(k) = k.constantize\nend\n",
                            "lib/b.rb" => "class Orphan\nend\n" }, roots: ["Root"])
      expect(report.candidates.map(&:fqn)).to eq(["Orphan"])
      expect(report.undecidable).to be_empty
    end

    # Issue #1734 — an interpolated `const_get` reaches into its receiver's namespace, and an implicit
    # receiver is the enclosing declaration. GitLab's `Migration[2.2]` builds the name one line up and looks it
    # up with `inherit = false`; nothing marked the `V*` family, so every version was a false candidate.
    describe "an interpolated const_get taints the receiver's namespace (#1734)" do
      let(:migration) do
        <<~RUBY
          module Gitlab
            module Database
              class Migration
                class V1_0; end
                class V2_0 < V1_0; end
                class Helper; end

                def self.[](version)
                  version = version.to_s
                  name = "V\#{version.tr('.', '_')}"
                  raise ArgumentError, "Unknown migration version: \#{version}" unless const_defined?(name, false)

                  const_get(name, false)
                end
              end
            end
          end
          class V9; end
        RUBY
      end

      it "demotes the members whose name starts with the literal head (the GitLab Migration[...] shape)" do
        report = report_for({ "lib/migration.rb" => migration,
                              "lib/main.rb" => "Gitlab::Database::Migration[2.2]\n" })
        expect(report.undecidable.to_h { [it.fqn, it.reason] })
          .to include("Gitlab::Database::Migration::V1_0" => a_string_including("const_get on an interpolated string"),
                      "Gitlab::Database::Migration::V2_0" => a_string_including("lib/migration.rb:13"))
        # A member the head cannot spell stays a candidate, and `inherit = false` keeps the lookup out of the
        # top level.
        expect(report.candidates.map(&:fqn)).to eq(%w[Gitlab::Database::Migration::Helper V9])
      end

      it "reads an inline interpolation the same way, and falls through to the top level by default" do
        report = report_for({ "lib/a.rb" => <<~RUBY, "lib/main.rb" => "Reg.for(1)\n" })
          class Reg
            class V1; end
            class Other; end
            def self.for(v) = const_get("V\#{v}")
          end
          class V9; end
          class W9; end
        RUBY
        expect(report.undecidable.map(&:fqn)).to contain_exactly("Reg::V1", "V9")
        expect(report.candidates.map(&:fqn)).to eq(%w[Reg::Other W9])
      end

      it "resolves a constant receiver against the call site's nesting" do
        report = report_for({ "lib/a.rb" => <<~RUBY, "lib/main.rb" => "Ns::Reg.for(1)\n" })
          module Ns
            module Handlers
              class HAlpha; end
              class Other; end
            end
            class Reg
              def self.for(k) = Handlers.const_get("H\#{k}", false)
            end
          end
        RUBY
        expect(report.undecidable.map(&:fqn)).to eq(["Ns::Handlers::HAlpha"])
        expect(report.candidates.map(&:fqn)).to eq(["Ns::Handlers::Other"])
      end

      # `Foo::Bar` declares nothing itself, so resolving it peels to `Foo`; anchoring there alone would look
      # for `Foo::V*` and miss the member the call can reach. An undeclared receiver may be an alias of
      # either, so both anchors stay.
      it "anchors at the written receiver as well when only part of it resolves" do
        report = report_for({ "lib/a.rb" => "module Foo; end\nclass Foo::Bar::V1; end\nclass Foo::V2; end\n" \
                                            "Foo::Bar.const_get(\"V\#{ARGV.first}\")\n" })
        expect(report.undecidable.map(&:fqn)).to contain_exactly("Foo::Bar::V1", "Foo::V2")
      end

      # A block parameter shadows the method's local: the literal assigned outside the block is not what the
      # block passes, and reading it as a reference hid a dead constant only that literal named.
      it "reads a name a block parameter or block-local shadows as a computed value" do
        report = report_for({ "lib/a.rb" => <<~RUBY })
          class TopLit; end
          class LocalLit; end
          module Shadow
            def self.go(list)
              name = "TopLit"
              list.each { |name| const_get(name) }
              other = "LocalLit"
              list.each { |x; other| const_get(other) }
            end
          end
          Shadow.go([])
        RUBY
        expect(report.candidates.map(&:fqn)).to eq(%w[LocalLit TopLit])
      end

      # A head that does not end in `::` is the start of a name for `constantize` too, which reaches the
      # top level only.
      it "taints every top-level name an interpolated constantize head starts" do
        decls = "class SubAlpha; end\nclass Sub; end\nmodule Ns\n  class SubBeta; end\nend\n"
        report = report_for({ "lib/a.rb" => "class Root\n  def go(k) = \"Sub\#{k}\".constantize\nend\n",
                              "lib/b.rb" => decls }, roots: ["Root"])
        expect(report.undecidable.map(&:fqn)).to contain_exactly("Sub", "SubAlpha")
        expect(report.candidates.map(&:fqn)).to eq(%w[Ns Ns::SubBeta])
      end
    end

    # Issue #4067 — a computed name with no literal head on a receiver the walk names can only reach what lies
    # beneath that receiver (and its ancestors), so those constants are undecidable rather than candidates.
    # On the top level alone it still bounds nothing.
    describe "a computed const_get name bounds its receiver's namespace (#4067)" do
      let(:exporters) do
        <<~RUBY
          module Exporters
            class Csv; end
            module Sub
              class Deep; end
            end
          end
          module Unrelated
            class Dead; end
          end
        RUBY
      end

      def computed(call)
        report_for({ "lib/exporters.rb" => exporters,
                     "lib/export.rb" => "class Export\n  def run(format) = #{call}.new\nend\n",
                     "bin/run.rb" => "Export.new.run(\"csv\")\n" })
      end

      it "demotes everything beneath a constant receiver and keeps an unrelated namespace a candidate" do
        report = computed("Exporters.const_get(format.capitalize)")
        expect(report.undecidable.to_h { [it.fqn, it.reason] })
          .to eq("Exporters::Csv" => "const_get on a computed value (lib/export.rb:2)",
                 "Exporters::Sub" => "const_get on a computed value (lib/export.rb:2)",
                 "Exporters::Sub::Deep" => "const_get on a computed value (lib/export.rb:2)")
        expect(report.candidates.map(&:fqn)).to eq(%w[Unrelated Unrelated::Dead])
      end

      it "reads an interpolation that starts the string and a name built in a local the same way" do
        [%(Exporters.const_get("\#{format.capitalize}")),
         "(name = format.capitalize; Exporters.const_get(name))"].each do |call|
          report = computed(call)
          expect(report.undecidable.map(&:fqn)).to contain_exactly("Exporters::Csv", "Exporters::Sub",
                                                                   "Exporters::Sub::Deep")
          expect(report.candidates.map(&:fqn)).to eq(%w[Unrelated Unrelated::Dead])
        end
      end

      # `const_get` returns a constant beneath its receiver, never the receiver: with the only reference to
      # `Exporters` sitting in an unreached method, `Exporters` stays a candidate while what it holds is demoted.
      it "does not demote the receiver itself" do
        report = report_for({ "lib/exporters.rb" => exporters,
                              "lib/export.rb" => "class Export\n  def run(f) = Exporters.const_get(f)\nend\n" })
        expect(report.undecidable.map(&:fqn)).to contain_exactly("Exporters::Csv", "Exporters::Sub",
                                                                 "Exporters::Sub::Deep")
        expect(report.candidates.map(&:fqn)).to eq(%w[Export Exporters Unrelated Unrelated::Dead])
      end

      # Guard: passes before and after the fix; it pins that the new bound stops at `Object`.
      it "bounds nothing on Object or the top level" do
        ["Object.const_get(format)", "::Object.const_get(format)"].each do |call|
          report = computed(call)
          expect(report.undecidable).to be_empty
          expect(report.candidates.map(&:fqn))
            .to eq(%w[Exporters Exporters::Csv Exporters::Sub Exporters::Sub::Deep Unrelated Unrelated::Dead])
        end
      end

      it "searches the receiver's superclass and mixins unless the call passes false" do
        source = <<~RUBY
          class Base
            class Pdf; end
          end
          module Mix
            class Xml; end
          end
          class Kid < Base
            include Mix
            class Own; end
          end
          class Lone
            class Kept; end
          end
        RUBY
        inherit = report_for({ "lib/a.rb" => source, "bin/run.rb" => "Kid.const_get(ARGV.first)\nLone\n" })
        expect(inherit.undecidable.map(&:fqn)).to contain_exactly("Base::Pdf", "Mix::Xml", "Kid::Own")
        expect(inherit.candidates.map(&:fqn)).to eq(["Lone::Kept"])

        own = report_for({ "lib/a.rb" => source, "bin/run.rb" => "Kid.const_get(ARGV.first, false)\nLone\n" })
        expect(own.undecidable.map(&:fqn)).to eq(["Kid::Own"])
        expect(own.candidates.map(&:fqn)).to eq(%w[Base::Pdf Lone::Kept Mix::Xml])
      end

      # The literal-head path already anchors an implicit receiver, `self` or `self.class` at the enclosing
      # declaration, and a computed name follows it there.
      it "anchors an implicit receiver at the enclosing declaration" do
        report = report_for({ "lib/a.rb" => <<~RUBY, "bin/run.rb" => "Reg.for(ARGV.first)\n" })
          class Reg
            class Handler; end
            def self.for(k) = const_get(k)
          end
          class Elsewhere; end
        RUBY
        expect(report.undecidable.map(&:fqn)).to eq(["Reg::Handler"])
        expect(report.candidates.map(&:fqn)).to eq(["Elsewhere"])
      end

      # A `self` in a method runs on whichever subclass, includer or extender it is called on, so the bound
      # reaches beneath each descendant too, as a literal's lookup does (#1878). `Other::Kept` is beneath no
      # descendant and stays a candidate.
      {
        "a singleton method on a subclass" => ["class Base\n  def self.make(k) = const_get(k)\nend\n" \
                                               "class Sub < Base\n  class Pdf; end\nend\n",
                                               "Sub.make(ARGV.first)\n", "Sub::Pdf"],
        "self.class in an instance method on a subclass" => ["class Base\n  def make(k) = self.class.const_get(k)\n" \
                                                             "end\nclass Sub < Base\n  class Pdf; end\nend\n",
                                                             "Sub.new.make(ARGV.first)\n", "Sub::Pdf"],
        "self.class in a module's method on an includer" => ["module Finder\n  " \
                                                             "def find(k) = self.class.const_get(k)\n" \
                                                             "end\nclass Host\n  include Finder\n  class Item; end\n" \
                                                             "end\n", "Host.new.find(ARGV.first)\n", "Host::Item"],
        "an implicit receiver in a module's method on an extender" => ["module Finder\n  def find(k) = const_get(k)\n" \
                                                                       "end\nclass Host\n  extend Finder\n  " \
                                                                       "class Item; end\nend\n",
                                                                       "Host.find(ARGV.first)\n", "Host::Item"],
        "an interpolated head on a subclass" => ["class Base\n  def self.make(k) = const_get(\"P\#{k}\")\nend\n" \
                                                 "class Sub < Base\n  class Pdf; end\nend\n",
                                                 "Sub.make(ARGV.first)\n", "Sub::Pdf"]
      }.each do |shape, (source, run, live)|
        it "reaches beneath a descendant for #{shape}" do
          report = report_for({ "lib/a.rb" => "#{source}module Other\n  class Kept; end\nend\n",
                                "bin/run.rb" => run })
          expect(report.undecidable.map(&:fqn)).to eq([live])
          expect(report.candidates.map(&:fqn)).to eq(%w[Other Other::Kept])
        end
      end
    end

    # Issues #4071 and #4072 — a `const_get` receiver written through a constant alias is read at what the
    # alias names, and a resolver called through `send` / `public_send` / `__send__` with a literal method name
    # is read as the direct call. `Unrelated::Dead` is reached by neither and stays a candidate.
    describe "a const_get through a constant alias or a send spelling (#4071, #4072)" do
      let(:exporters) do
        <<~RUBY
          module Exporters
            class Csv; end
            module Sub
              class Deep; end
            end
          end
          module Unrelated
            class Dead; end
          end
        RUBY
      end

      def run(call, prelude: "E = Exporters\n")
        report_for({ "lib/exporters.rb" => "#{exporters}#{prelude}", "bin/run.rb" => "p #{call}\n" })
      end

      def expect_read(report, undecidable:, candidates:)
        expect(report.undecidable.map(&:fqn)).to match_array(undecidable)
        expect(report.candidates.map(&:fqn)).to eq(candidates)
      end

      it "anchors a literal, a literal-head and a computed name at the alias's value (#4071)" do
        expect_read(run(%(E.const_get("Csv"))), undecidable: [],
                                                candidates: %w[Exporters::Sub Exporters::Sub::Deep Unrelated
                                                               Unrelated::Dead])
        expect_read(run(%(E.const_get("Sub::\#{ARGV.first}"))),
                    undecidable: %w[Exporters::Sub Exporters::Sub::Deep],
                    candidates: %w[Exporters::Csv Unrelated Unrelated::Dead])
        expect_read(run("E.const_get(ARGV.first)"),
                    undecidable: %w[Exporters::Csv Exporters::Sub Exporters::Sub::Deep],
                    candidates: %w[Unrelated Unrelated::Dead])
      end

      it "follows an aliased head, an alias of an alias and an alias written in a namespace" do
        expect_read(run("E::Sub.const_get(ARGV.first)"), undecidable: %w[Exporters::Sub::Deep],
                                                         candidates: %w[Exporters::Csv Unrelated Unrelated::Dead])
        expect_read(run(%(F.const_get("Csv")), prelude: "E = Exporters\nF = E\n"),
                    undecidable: [], candidates: %w[Exporters::Sub Exporters::Sub::Deep Unrelated Unrelated::Dead])
        expect_read(run("App::E.const_get(ARGV.first)", prelude: "module App\n  E = ::Exporters\nend\n"),
                    undecidable: %w[Exporters::Csv Exporters::Sub Exporters::Sub::Deep],
                    candidates: %w[Unrelated Unrelated::Dead])
      end

      # An alias assigned two values may hold either, so the site is read at both. The alias's own value is a
      # written reference, so both namespaces are reached and nothing is left a candidate.
      it "reads an alias assigned two constants at each" do
        expect_read(run("E.const_get(ARGV.first)", prelude: "E = Exporters if ARGV.empty?\nE = Unrelated\n"),
                    undecidable: %w[Exporters::Csv Exporters::Sub Exporters::Sub::Deep Unrelated::Dead],
                    candidates: [])
      end

      # Passes on the base too: it pins that an alias whose value the walk cannot resolve (a gem's constant) is
      # no anchor, so the literal is still read at the top level, as for any unknown receiver.
      it "keeps an alias of an unresolved constant read as before" do
        report = report_for({ "lib/exporters.rb" => "#{exporters}E = SomeGem::Exporters\nclass Csv; end\n",
                              "bin/run.rb" => %(p E.const_get("Csv")\n) })
        expect(report.candidates.map(&:fqn))
          .to eq(%w[Exporters Exporters::Csv Exporters::Sub Exporters::Sub::Deep Unrelated Unrelated::Dead])
      end

      # Review of #4073 — every write form that gives a constant another constant's value is an alias.
      {
        "a constant path write" => ["module App; end\nApp::E = Exporters\n", "App::E"],
        "a self:: write in a module body" => ["module App\n  self::E = Exporters\nend\n", "App::E"],
        "an ||= write" => ["E ||= Exporters\n", "E"],
        "the outer name of a chained write" => ["E = F = Exporters\n", "E"],
        "the inner name of a chained write" => ["E = F = Exporters\n", "F"],
        "a positional multiple assignment" => ["E, F = Exporters, Unrelated\n", "E"],
        "a rooted path write in a module body" => ["module App\n  ::E = Exporters\nend\n", "E"],
        "a constant path ||= write" => ["module App; end\nApp::E ||= Exporters\n", "App::E"]
      }.each do |shape, (prelude, receiver)|
        it "reads #{shape} as an alias" do
          report = run(%(#{receiver}.const_get("Csv")), prelude: prelude)
          expect(report.candidates.map(&:fqn)).to include("Exporters::Sub")
          expect(report.candidates.map(&:fqn)).not_to include("Exporters::Csv")
          expect(report.undecidable).to be_empty
        end
      end

      it "pairs each name of a multiple assignment with its own value" do
        report = run(%(F.const_get("Dead")), prelude: "E, F = Exporters, Unrelated\n")
        expect(report.candidates.map(&:fqn)).to eq(%w[Exporters::Csv Exporters::Sub Exporters::Sub::Deep])
      end

      # A splat on either side, or a different number of names and values, pairs nothing.
      it "records no alias from a multiple assignment it cannot pair" do
        [["E, F = Exporters, Unrelated, Exporters\n", "E"], ["E, F, *G = Exporters, Unrelated\n", "E"],
         ["E, F = *[], Exporters\n", "F"]].each do |prelude, receiver|
          report = run(%(#{receiver}.const_get("Csv")), prelude: prelude)
          expect(report.candidates.map(&:fqn)).to include("Exporters::Csv")
        end
      end

      # `App::Missing` resolves only by peeling to `App`, so the alias is not `App::E`.
      it "drops an alias written under an owner that does not resolve as a whole" do
        report = run(%(App::E.const_get("Csv")), prelude: "module App; end\nApp::Missing::E = Exporters\n")
        expect(report.candidates.map(&:fqn)).to include("Exporters::Csv")
      end

      def nested(body, bin, outer: "")
        report_for({ "lib/exporters.rb" => "#{exporters}#{outer}module App\n#{body}end\n", "bin/run.rb" => bin })
      end

      it "finds an alias written in the enclosing namespace" do
        report = nested(%(  E = Exporters\n  def self.r = E.const_get("Csv")\n), "App.r\n")
        expect(report.candidates.map(&:fqn)).to eq(%w[Exporters::Sub Exporters::Sub::Deep Unrelated Unrelated::Dead])
      end

      # Ruby's lookup takes the nearer constant: `App::E`, the alias, before the top-level class `E`.
      it "prefers a nearer alias to a farther declaration of the same name" do
        literal = nested(%(  E = Exporters\n  def self.r = E.const_get("Csv")\n), "App.r\nE\n", outer: "class E; end\n")
        expect(literal.candidates.map(&:fqn)).to eq(%w[Exporters::Sub Exporters::Sub::Deep Unrelated Unrelated::Dead])

        computed = nested("  E = Exporters\n  def self.r = E.const_get(ARGV.first)\n", "App.r\nE\n",
                          outer: "class E; end\n")
        expect(computed.undecidable.map(&:fqn)).to contain_exactly("Exporters::Csv", "Exporters::Sub",
                                                                   "Exporters::Sub::Deep")
      end

      it "reads an alias's value through a nearer alias before a farther declaration" do
        report = nested(%(  E = Exporters\n  F = E\n  def self.r = F.const_get("Csv")\n), "App.r\nE\n",
                        outer: "class E; end\n")
        expect(report.candidates.map(&:fqn)).to eq(%w[Exporters::Sub Exporters::Sub::Deep Unrelated Unrelated::Dead])
      end

      it "prefers a nearer declaration of the whole receiver to an alias of its head" do
        report = report_for({ "lib/exporters.rb" => "#{exporters}E = Exporters\n" \
                                                    "module App\n  def self.r = E::Sub.const_get(\"Deep\")\nend\n" \
                                                    "class App::E::Sub\n  class Deep; end\nend\n",
                              "bin/run.rb" => "App.r\n" })
        expect(report.candidates.map(&:fqn)).to include("Exporters::Sub::Deep")
        expect(report.candidates.map(&:fqn)).not_to include("App::E::Sub::Deep")
      end

      it "prefers a nearer declaration to a farther alias" do
        report = nested(%(  class E\n    class Csv; end\n  end\n  def self.r = E.const_get("Csv")\n), "App.r\n",
                        outer: "E = Exporters\n")
        expect(report.candidates.map(&:fqn)).to include("Exporters::Csv")
        expect(report.candidates.map(&:fqn)).not_to include("App::E::Csv")
      end

      it "prefers a declaration an ancestor holds to a top-level alias" do
        report = report_for({ "lib/exporters.rb" => "#{exporters}E = Exporters\n" \
                                                    "class Base\n  class E\n    class Csv; end\n  end\nend\n" \
                                                    "class Kid < Base\n  def self.r = E.const_get(\"Csv\")\nend\n",
                              "bin/run.rb" => "Kid.r\n" })
        expect(report.candidates.map(&:fqn)).to include("Exporters::Csv")
        expect(report.candidates.map(&:fqn)).not_to include("Base::E::Csv")
      end

      def inherited(source, outer: "")
        report_for({ "lib/exporters.rb" => "#{exporters}#{outer}#{source}", "bin/run.rb" => "Kid.r\nE\n" })
      end

      # Ruby's lookup searches the innermost scope's ancestors before the top level, so an alias one of them
      # holds is found there.
      it "follows an alias a superclass or an included module holds" do
        [["class Base\n  E = Exporters\nend\nclass Kid < Base\n", "class E; end\n"],
         ["module Mix\n  E = Exporters\nend\nclass Kid\n  include Mix\n", "class E; end\n"],
         ["class Base; end\nBase::E = Exporters\nclass Kid < Base\n", "class E; end\n"]].each do |head, outer|
          literal = inherited(%(#{head}  def self.r = E.const_get("Csv")\nend\n), outer: outer)
          expect(literal.candidates.map(&:fqn)).to eq(%w[Exporters::Sub Exporters::Sub::Deep Unrelated Unrelated::Dead])
        end
      end

      # Ruby finds `Mix::E` before the alias `Base::E` (`Kid.ancestors` is `[Kid, Mix, Base]`), but the walk does
      # not order ancestors as Ruby does, so every ancestor holding the name is read: `Mix::E::Csv` and, through
      # the alias, `Exporters::Csv`.
      it "reads every ancestor that holds the name" do
        report = inherited(<<~RUBY)
          class Base
            E = Exporters
          end
          module Mix
            class E
              class Csv; end
            end
          end
          class Kid < Base
            include Mix
            def self.r = E.const_get("Csv")
          end
        RUBY
        expect(report.candidates.map(&:fqn)).not_to include("Exporters::Csv", "Mix::E::Csv")
      end

      # Ruby searches the latest `include` first (`B1` here), while the walk lists them as written, so both
      # aliases are read.
      it "reads an alias every included module holds" do
        ["  include A1\n  include B1\n", "  include A1, B1\n"].each do |includes|
          report = report_for({ "lib/exporters.rb" => "#{exporters}module A1\n  E = Unrelated\nend\n" \
                                                      "module B1\n  E = Exporters\nend\nclass Host\n#{includes}  " \
                                                      "def self.r = E.const_get(\"Csv\")\nend\n",
                                "bin/run.rb" => "Host.r\n" })
          expect(report.candidates.map(&:fqn)).not_to include("Exporters::Csv")
        end
      end

      # A rooted receiver is looked up at the top level alone, never through the enclosing class's ancestors.
      it "reads a rooted receiver at the top level even where an ancestor holds the name" do
        report = inherited(<<~RUBY, outer: "E = Exporters\n")
          class Base
            E = Unrelated
          end
          class Kid < Base
            def self.r = ::E.const_get("Csv")
          end
        RUBY
        expect(report.candidates.map(&:fqn)).not_to include("Exporters::Csv")
      end

      # `Base::E::Sub` is declared though `Base::E` is not, so the ancestor holds the whole receiver and the alias
      # of its head is not read.
      it "lets an ancestor's declaration of the whole receiver win over a top-level alias of its head" do
        report = report_for({ "lib/exporters.rb" => "#{exporters}E = Exporters\nclass Base; end\n" \
                                                    "class Base::E::Sub\n  class Deep; end\nend\n" \
                                                    "class Kid < Base\n  def self.r = E::Sub.const_get(\"Deep\")\nend\n",
                              "bin/run.rb" => "Kid.r\n" })
        expect(report.candidates.map(&:fqn)).to include("Exporters::Sub::Deep")
        expect(report.candidates.map(&:fqn)).not_to include("Base::E::Sub::Deep")
      end

      # A class the referring file declares outside the analysed paths shadows an alias of the same name, as it
      # shadows any reference written in that file (#1732).
      it "lets a same-file shadow win over an alias" do
        lib = Rigor::Analysis::Reachability::Scan.call(path: "lib/exporters.rb", source: "#{exporters}E = Exporters\n")
        bin = Rigor::Analysis::Reachability::Scan.call(path: "bin/run.rb",
                                                       source: %(class E; end\np E.const_get("Csv")\n))
        report = Rigor::Analysis::Reachability::Graph.new(
          declarations: lib.declarations, references: lib.references + bin.references,
          dynamic_uses: lib.dynamic_uses + bin.dynamic_uses, aliases: lib.aliases + bin.aliases,
          shadows: bin.declarations
        ).report
        expect(report.candidates.map(&:fqn)).to include("Exporters::Csv")
      end

      it "resolves an alias's value in the nesting it is written in" do
        report = run(%(Exporters::S.const_get("Deep")), prelude: "module Exporters\n  S = Sub\nend\n")
        expect(report.candidates.map(&:fqn)).to eq(%w[Exporters::Csv Unrelated Unrelated::Dead])
      end

      it "reads an alias cycle as an unresolved value" do
        report = run(%(F.const_get("Csv")), prelude: "E = F unless defined?(E)\nF = E\n")
        expect(report.candidates.map(&:fqn)).to include("Exporters::Csv")
      end

      # `Exporters::Missing` resolves only by peeling to `Exporters`, so it names no declaration the walk knows.
      it "does not read an alias of an undeclared member as its owner" do
        report = run(%(E.const_get("Csv")), prelude: "E = Exporters::Missing\n")
        expect(report.candidates.map(&:fqn)).to include("Exporters::Csv")
      end

      # The alias names `Exporters`, so the top-level `Csv` is not what Ruby finds.
      it "drops the as-written reading when every value resolves" do
        report = run(%(E.const_get("Csv")), prelude: "E = Exporters\nclass Csv; end\n")
        expect(report.candidates.map(&:fqn)).to include("Csv")
        expect(report.candidates.map(&:fqn)).not_to include("Exporters::Csv")
      end

      it "reads every send spelling with a literal symbol or string name as the direct call (#4072)" do
        %w[send public_send __send__].product([":const_get", '"const_get"']).each do |verb, name|
          expect_read(run(%(Exporters.#{verb}(#{name}, "Csv"))),
                      undecidable: [], candidates: %w[Exporters::Sub Exporters::Sub::Deep Unrelated Unrelated::Dead])
          expect_read(run(%(Exporters.#{verb}(#{name}, "Sub::\#{ARGV.first}"))),
                      undecidable: %w[Exporters::Sub Exporters::Sub::Deep],
                      candidates: %w[Exporters::Csv Unrelated Unrelated::Dead])
          expect_read(run("Exporters.#{verb}(#{name}, ARGV.first)"),
                      undecidable: %w[Exporters::Csv Exporters::Sub Exporters::Sub::Deep],
                      candidates: %w[Unrelated Unrelated::Dead])
        end
      end

      it "passes the arguments after the name through, inherit flag included" do
        source = "class Base\n  class Pdf; end\nend\nclass Kid < Base\n  class Own; end\nend\n"
        own = report_for({ "lib/a.rb" => source, "bin/run.rb" => "Kid.send(:const_get, ARGV.first, false)\n" })
        expect(own.undecidable.map(&:fqn)).to eq(["Kid::Own"])
        expect(own.candidates.map(&:fqn)).to eq(["Base::Pdf"])
      end

      it "reads constantize and safe_constantize through send" do
        %w[constantize safe_constantize].each do |resolver|
          expect_read(run(%("Exporters::Csv".public_send(:#{resolver}))),
                      undecidable: [], candidates: %w[Exporters::Sub Exporters::Sub::Deep Unrelated Unrelated::Dead])
        end
      end

      it "combines an alias receiver with a send spelling" do
        expect_read(run(%(E.send(:const_get, "Csv"))),
                    undecidable: [], candidates: %w[Exporters::Sub Exporters::Sub::Deep Unrelated Unrelated::Dead])
      end

      # Guard: passes before and after the fix. A computed method name may be anything, so it records nothing.
      it "reads a computed method name as before" do
        expect_read(run(%(Exporters.send(ARGV.first, "Csv"))),
                    undecidable: [], candidates: %w[Exporters::Csv Exporters::Sub Exporters::Sub::Deep Unrelated
                                                    Unrelated::Dead])
      end

      # Left out of #4072: `method(:const_get).call(…)` is a Method object called later, which this walk does
      # not follow. Flip this when it does.
      it "does not yet follow method(:const_get).call" do
        pending "method(:const_get).call is not read as a const_get (#4072, left out)"
        expect(run(%(Exporters.method(:const_get).call("Csv"))).candidates.map(&:fqn)).not_to include("Exporters::Csv")
      end

      # Issue #4074 — an ordinary written reference is read through the same alias table and lookup as a
      # `const_get` receiver: `E::Csv` names `Exporters::Csv`, and the unreferenced siblings stay candidates.
      describe "a written reference through a constant alias (#4074)" do
        it "reads a reference whose head is an alias at the alias's value" do
          expect_read(run("E::Csv"), undecidable: [],
                                     candidates: %w[Exporters::Sub Exporters::Sub::Deep Unrelated Unrelated::Dead])
        end

        # `M::E::Csv` reads `M` as well as what `M::E` names.
        it "reads a nested alias and keeps the namespace it is written in" do
          expect_read(run("M::E::Csv", prelude: "module M\n  E = ::Exporters\nend\n"),
                      undecidable: [], candidates: %w[Exporters::Sub Exporters::Sub::Deep Unrelated Unrelated::Dead])
        end

        # Guard: passes before and after the fix. The alias's value is itself a written reference, so a bare
        # `p E` keeps `Exporters` reached through the alias write, and names none of its members.
        it "counts a bare reference to the alias as a use of what it names" do
          expect_read(run("E"), undecidable: [],
                                candidates: %w[Exporters::Csv Exporters::Sub Exporters::Sub::Deep Unrelated
                                               Unrelated::Dead])
        end

        # Ruby reads `App::E`, the alias, before the top-level class `E`.
        it "prefers a nearer alias to a farther declaration of the same name" do
          report = report_for({ "lib/exporters.rb" => "#{exporters}class E\n  class Csv; end\nend\n" \
                                                      "module App\n  E = Exporters\n  def self.r = E::Csv\nend\n",
                                "bin/run.rb" => "App.r\n" })
          expect(report.candidates.map(&:fqn)).to include("E", "E::Csv", "Unrelated::Dead")
          expect(report.candidates.map(&:fqn)).not_to include("Exporters::Csv")
        end

        # Guard: passes before and after the fix. A nearer declaration is still the answer.
        it "prefers a nearer declaration to a farther alias" do
          report = report_for({ "lib/exporters.rb" => "#{exporters}E = Exporters\n" \
                                                      "module App\n  class E\n    class Csv; end\n  end\n  " \
                                                      "def self.r = E::Csv\nend\n",
                                "bin/run.rb" => "App.r\n" })
          expect(report.candidates.map(&:fqn)).to include("Exporters::Csv")
          expect(report.candidates.map(&:fqn)).not_to include("App::E::Csv")
        end

        # Passes on the base too: it pins that an alias of a gem constant keeps the reading the walk had
        # before, the top-level `E::Csv`.
        it "keeps the as-written reading beside an alias whose value does not resolve" do
          report = report_for({ "lib/exporters.rb" => "#{exporters}class E\n  class Csv; end\nend\n" \
                                                      "module App\n  E = SomeGem::Exporters\n  " \
                                                      "def self.r = E::Csv\nend\n",
                                "bin/run.rb" => "App.r\n" })
          expect(report.candidates.map(&:fqn)).not_to include("E::Csv")
          expect(report.candidates.map(&:fqn)).to include("Exporters::Csv", "Unrelated::Dead")
        end

        # Ruby resolves `A` first, to the nearer `App::A`, and reads `B` from it: `App::Base::B`. The top-level
        # `A::B` alias is not what `A::B` names, so the reading as written is kept (review of #4078).
        it "resolves an aliased head's first segment before the alias under it" do
          prelude = "module A\n  B = Exporters\nend\nmodule App\n  class Base\n    class B; end\n  end\n  " \
                    "class A < Base; end\n"
          [%(def self.r = A::B\n), %(def self.r = A::B.const_get("Csv")\n)].each do |body|
            report = report_for({ "lib/exporters.rb" => "#{exporters}#{prelude}  #{body}end\n",
                                  "bin/run.rb" => "App.r\n" })
            expect(report.candidates.map(&:fqn)).not_to include("App::A", "App::Base")
            expect(report.candidates.map(&:fqn)).to include("Unrelated::Dead")
          end
        end

        # Passes on the base too: it pins that a declaration of the whole written path under the alias wins.
        it "prefers a declaration of the whole receiver to an alias of its qualified head" do
          report = report_for({ "lib/exporters.rb" => "#{exporters}module A\n  B = Exporters\nend\n" \
                                                      "class A::B::Sub\n  class Deep; end\nend\n",
                                "bin/run.rb" => %(p A::B::Sub.const_get("Deep")\n) })
          expect(report.candidates.map(&:fqn)).to include("Exporters::Sub::Deep")
          expect(report.candidates.map(&:fqn)).not_to include("A::B::Sub::Deep")
        end

        # A class the referring file declares outside the analysed paths is what its alias names (#1732), so
        # `E::Csv` reads that stub, not the owned `Exporters` it would peel to.
        it "resolves an alias's value against the referring file's own declarations" do
          lib = Rigor::Analysis::Reachability::Scan.call(path: "lib/exporters.rb", source: exporters)
          bin = Rigor::Analysis::Reachability::Scan.call(
            path: "bin/run.rb", source: "module Exporters\n  class Stub; end\nend\nE = Exporters::Stub\np E::Csv\n"
          )
          report = Rigor::Analysis::Reachability::Graph.new(
            declarations: lib.declarations, references: lib.references + bin.references,
            aliases: lib.aliases + bin.aliases, shadows: bin.declarations
          ).report
          expect(report.candidates.map(&:fqn)).to include("Exporters", "Unrelated::Dead")
        end
      end

      # Issue #4075 — Ruby's constant lookup never searches a module `extend`ed onto the cref, though a
      # `class << self` body's does. A declaration reached only through `extend` is read beside the lookup's
      # other answer, never in place of it, so neither reading leaves a used constant a candidate.
      describe "a declaration reached only through extend (#4075)" do
        def extended(body, outer:)
          report_for({ "lib/exporters.rb" => "#{exporters}#{outer}class Host\n  extend Mix\n#{body}end\n",
                       "bin/run.rb" => "Host.r\n" })
        end

        let(:foos) do
          "class Foo\n  class A; end\n  class B; end\nend\nmodule Mix\n  class Foo\n    class A; end\n  end\nend\n"
        end

        it "keeps the top-level alias beside an extended module's declaration of the name" do
          report = extended(%(  def self.r = E.const_get("Csv")\n),
                            outer: "E = Exporters\nmodule Mix\n  class E; end\nend\n")
          expect(report.candidates.map(&:fqn)).to eq(%w[Exporters::Sub Exporters::Sub::Deep Unrelated Unrelated::Dead])
        end

        # The reverse shape: an extended module's alias is read beside the top-level declaration Ruby finds.
        it "keeps the top-level declaration beside an extended module's alias of the name" do
          report = extended(%(  def self.r = E.const_get("Csv")\n),
                            outer: "class E\n  class Csv; end\nend\nmodule Mix\n  E = Exporters\nend\n")
          expect(report.candidates.map(&:fqn)).not_to include("E::Csv", "Exporters::Csv")
          expect(report.candidates.map(&:fqn)).to include("Exporters::Sub", "Unrelated::Dead")
        end

        it "resolves a written reference at the top level and keeps the extended module's beside it" do
          report = extended("  def self.r = Foo\n", outer: foos)
          expect(report.candidates.map(&:fqn)).not_to include("Foo", "Mix::Foo")
          expect(report.candidates.map(&:fqn)).to include("Foo::A", "Mix::Foo::A", "Unrelated::Dead")
        end

        it "reads a literal const_get at each receiver" do
          report = extended(%(  def self.r = Foo.const_get("A")\n), outer: foos)
          expect(report.candidates.map(&:fqn)).not_to include("Foo::A", "Mix::Foo::A")
          expect(report.candidates.map(&:fqn)).to include("Foo::B", "Unrelated::Dead")
        end

        it "anchors a computed const_get at each receiver" do
          report = extended("  def self.r = Foo.const_get(ARGV.first)\n", outer: foos)
          expect(report.undecidable.map(&:fqn)).to contain_exactly("Foo::A", "Foo::B", "Mix::Foo::A")
          expect(report.candidates.map(&:fqn)).to include("Unrelated::Dead")
        end

        # A module both included and extended is an ancestor through the `include` (review of #4078).
        it "keeps a module both included and extended as an ancestor" do
          report = report_for({ "lib/exporters.rb" => "#{exporters}#{foos}class Host\n  include Mix\n  extend Mix\n  " \
                                                      "def self.r = Foo::A\nend\n",
                                "bin/run.rb" => "Host.r\n" })
          expect(report.candidates.map(&:fqn)).not_to include("Mix::Foo::A")
          expect(report.candidates.map(&:fqn)).to include("Foo::A", "Unrelated::Dead")
        end

        # A `class << self` body's lookup searches the extended `Mix`, so `App` there is `Mix::App` and the alias
        # is `Mix::App::E`. The walk reads that body in `Host`'s nesting, where `Mix::App` is found only through
        # `extend`; with no other reading, the extend-only one is the answer.
        it "answers the extend-only reading when the lookup finds nothing else" do
          bin = report_for({ "lib/exporters.rb" => "#{exporters}module Mix\n  module App; end\nend\n" \
                                                   "class Host\n  extend Mix\n  class << self\n    " \
                                                   "App::E = Exporters\n  end\nend\n",
                             "bin/run.rb" => %(Host\np Mix::App::E.const_get("Csv")\n) })
          expect(bin.candidates.map(&:fqn)).not_to include("Exporters::Csv")
          expect(bin.candidates.map(&:fqn)).to include("Exporters::Sub", "Unrelated::Dead")
        end

        # `A` in `Host` is the top-level `A`, and `Mix::A` beside it, through `extend`. The alias `Mix::A::B` is
        # read beside the declaration `A::B`, so both `A::B::Csv` and `Exporters::Csv` are reached.
        it "reads a qualified head's declaration beside an extend-only alias" do
          report = report_for({ "lib/a.rb" => "module Exporters\n  class Csv; end\nend\nmodule A\n  class B\n    " \
                                              "class Csv; end\n  end\nend\nmodule Mix\n  module A\n    " \
                                              "B = ::Exporters\n  end\nend\nclass Host\n  extend Mix\n  " \
                                              "def self.r = A::B::Csv\nend\n",
                                "bin/run.rb" => "Host.r\n" })
          expect(report.candidates.map(&:fqn)).to eq(%w[Mix::A])
        end

        it "reads a qualified head's alias beside an extend-only declaration" do
          report = report_for({ "lib/a.rb" => "module Exporters\n  class Csv; end\nend\nmodule A\n  " \
                                              "B = ::Exporters\nend\nmodule Mix\n  module A\n    class B\n      " \
                                              "class Csv; end\n    end\n  end\nend\nclass Host\n  extend Mix\n  " \
                                              "def self.r = A::B::Csv\nend\n",
                                "bin/run.rb" => "Host.r\n" })
          expect(report.candidates.map(&:fqn)).not_to include("Exporters::Csv", "Mix::A::B::Csv")
        end

        it "reads an alias's value at each reading" do
          report = extended(%(  F = Foo\n  def self.r = F.const_get("A")\n), outer: foos)
          expect(report.candidates.map(&:fqn)).not_to include("Foo::A", "Mix::Foo::A")
          expect(report.candidates.map(&:fqn)).to include("Foo::B", "Unrelated::Dead")
        end
      end
    end

    # Issue #1761 — a literal `const_get` is looked up where Ruby looks it up: the receiver, its ancestors
    # unless `inherit = false`, then the top level unless `inherit = false`. Resolving it at the top level
    # alone left the receiver's own constant a false candidate, and a dead same-named top-level one
    # reachable.
    describe "a literal const_get resolves against its receiver (#1761)" do
      it "resolves an implicit-receiver literal in the enclosing declaration, not at the top level" do
        report = report_for({ "lib/a.rb" => <<~RUBY, "lib/main.rb" => "LitInside.go\nLitSym.go\nAfter.go\n" })
          class Inner1; end
          class Inner2; end
          class Early; end
          module LitInside
            class Inner1; end
            def self.go = const_get("Inner1")
          end
          module LitSym
            class Inner2; end
            def self.go = self.const_get(:Inner2)
          end
          module After
            class Early; end
            def self.go
              n = "Early"
              const_get(n)
            end
          end
        RUBY
        expect(report.candidates.map(&:fqn)).to eq(%w[Early Inner1 Inner2])
      end

      it "still falls through to the top level when the receiver does not declare the name" do
        report = report_for({ "lib/a.rb" => <<~RUBY, "lib/main.rb" => "Holder.go\n" })
          class OnlyTop; end
          module Holder
            def self.go = const_get("OnlyTop")
          end
        RUBY
        expect(report.candidates.map(&:fqn)).to be_empty
      end

      it "resolves a constant receiver against the call site's nesting, and honours inherit = false" do
        report = report_for({ "lib/a.rb" => <<~RUBY, "lib/main.rb" => "Ns::Reg.go\n" })
          class HAlpha; end
          class TopOnly; end
          module Ns
            module Handlers
              class HAlpha; end
            end
            class Reg
              def self.go
                Handlers.const_get("HAlpha")
                Handlers.const_get("TopOnly", false)
              end
            end
          end
        RUBY
        expect(report.candidates.map(&:fqn)).to eq(%w[HAlpha TopOnly])
      end

      # An unknown receiver is not confined by `inherit = false`: it may be anything, so the name keeps the
      # top-level reading it had.
      it "keeps the top-level reading for an unknown receiver" do
        report = report_for({ "lib/a.rb" => <<~RUBY, "lib/main.rb" => "Box.go(Object)\n" })
          class Target; end
          class Box
            def self.go(k) = k.const_get("Target", false)
          end
        RUBY
        expect(report.candidates.map(&:fqn)).to be_empty
      end

      it "searches the receiver's superclass chain and mixins unless inherit = false" do
        report = report_for({ "lib/a.rb" => <<~RUBY, "lib/main.rb" => "Kid.go\n" })
          class Z1; end
          class Z2; end
          class Z3; end
          class Mom
            class Z1; end
            class Z3; end
          end
          module Mixin
            class Z2; end
          end
          class Kid < Mom
            include Mixin
            def self.go
              const_get("Z1")
              Kid.const_get(:Z2)
              const_get("Z3", false)
            end
          end
        RUBY
        # A name found only through an ancestor keeps the top-level one too: the walk resolves an ancestor
        # as written and may pick the wrong one. `Z3` with `inherit = false` reaches neither `Mom::Z3` nor
        # the top-level `Z3`.
        expect(report.candidates.map(&:fqn)).to eq(%w[Mom::Z3 Z3])
      end

      # A concern's `included do` runs on the including class, which this reading cannot name, so a literal
      # there is read both against the concern and at the top level.
      it "reads a literal inside a block that rebinds self both at the declaration and at the top level" do
        report = report_for({ "lib/a.rb" => <<~RUBY, "lib/main.rb" => "Concern\n" })
          class Thing; end
          module Concern
            class Thing; end
            included do
              const_get("Thing")
            end
          end
        RUBY
        expect(report.candidates.map(&:fqn)).to be_empty
      end

      # Round-2 review of #1767: shapes where the enclosing declaration is not where Ruby looks. Each keeps the
      # live top-level constant reachable.
      it "keeps the top level for an ancestor brought in by extend" do
        report = report_for({ "lib/a.rb" => <<~RUBY, "lib/main.rb" => "Widget.go\n" })
          class Foo; end
          module Finder
            class Foo; end
          end
          class Widget
            extend Finder
            def self.go = const_get(:Foo)
          end
        RUBY
        expect(report.candidates.map(&:fqn)).not_to include("Foo")
      end

      it "reads self.class.const_get in a singleton method at the top level" do
        report = report_for({ "lib/a.rb" => <<~RUBY, "lib/main.rb" => "Host.go\nHost.run\n" })
          class Foo; end
          class Bar; end
          class Host
            class Foo; end
            class Bar; end
            def self.go = self.class.const_get(:Foo)
            class << self
              def run = self.class.const_get(:Bar)
            end
          end
        RUBY
        expect(report.candidates.map(&:fqn)).to eq(%w[Host::Bar Host::Foo])
      end

      it "keeps the top level for a method defined on another object" do
        report = report_for({ "lib/a.rb" => <<~RUBY, "lib/main.rb" => "Other.x\nOther.y\n" })
          class Foo; end
          class Bar; end
          class Other; end
          class Reg
            class Foo; end
            class Bar; end
            def Other.x = const_get(:Foo)
            class << Other
              def y = const_get(:Bar)
            end
          end
        RUBY
        expect(report.candidates.map(&:fqn)).not_to include("Foo", "Bar")
      end

      it "finds the superclass of a compactly named class wherever it could resolve" do
        report = report_for({ "lib/a.rb" => <<~RUBY, "lib/main.rb" => "Api::Thing.go\n" })
          class Base
            class Foo; end
          end
          module Api
            class Base
              class Foo; end
            end
          end
          class Api::Thing < Base
            def self.go = const_get(:Foo)
          end
        RUBY
        expect(report.candidates.map(&:fqn)).not_to include("Base::Foo")
      end

      # Round-3 review of #1767: `self.class` in a module's instance method is the includer's class, or
      # `Module` under `module_function`; a def nested in another def lands on a cref the walk cannot name.
      it "keeps the top level for self.class in a module method and in a nested def" do
        report = report_for({ "lib/a.rb" => <<~RUBY, "lib/main.rb" => "Mod.x\nHost.foo\nHost.bar\n" })
          class Foo; end
          class Bar; end
          module Mod
            class Foo; end
            module_function
            def x = self.class.const_get(:Foo)
          end
          class Host
            class Bar; end
            class << self
              def foo
                def bar = self.class.const_get(:Bar)
              end
            end
          end
        RUBY
        expect(report.candidates.map(&:fqn)).not_to include("Foo", "Bar")
      end

      it "keeps the top level for a literal in a DSL block whose self it cannot name" do
        report = report_for({ "lib/a.rb" => <<~RUBY, "lib/main.rb" => "Conf\n" })
          class Foo; end
          class Conf
            class Foo; end
            configure { const_get(:Foo) }
          end
        RUBY
        expect(report.candidates.map(&:fqn)).to be_empty
      end

      # A receiver resolved only by peeling (`Outer::Missing` to `Outer`) is unknown: `const_get` never
      # searches its lexical parent, and anchoring there made the live top-level `Foo` a candidate.
      it "reads a literal on a partly-resolved receiver at the top level" do
        report = report_for({ "lib/a.rb" => <<~RUBY, "lib/main.rb" => "User.go\nOuter\n" })
          class Foo; end
          class Other; end
          module Outer
            class Foo; end
            Missing = Other
          end
          class User
            def self.go
              Outer::Missing.const_get(:Foo)
              Outer::Missing.const_get(:Other, false)
            end
          end
        RUBY
        expect(report.candidates.map(&:fqn)).to eq(["Outer::Foo"])
      end

      # In a `class << self` body outside its methods `self` is the singleton class, whose ancestors do not
      # include the class, so the lookup is the top level's.
      it "reads a literal in a class << self body at the top level, and in its methods at the class" do
        report = report_for({ "lib/a.rb" => <<~RUBY, "lib/main.rb" => "Host.go\n" })
          class Foo; end
          class Bar; end
          class Host
            class Foo; end
            class Bar; end
            class << self
              const_get(:Foo)
              def go = const_get(:Bar)
            end
          end
        RUBY
        expect(report.candidates.map(&:fqn)).to eq(%w[Bar Host::Foo])
      end

      it "credits a literal const_get in a spec file to the test role" do
        report = report_for({ "app/models/target.rb" => "class Target; end\n",
                              "spec/models/target_spec.rb" => "Object.const_get(\"Target\")\n" })
        expect(report.test_only.map(&:fqn)).to eq(["Target"])
      end
    end

    # Issue #1878 — `self` in a method is whichever subclass, includer or extender it runs on, and in
    # `Other.instance_eval { }` it is `Other`. Reading the call at the enclosing declaration alone left a
    # constant only the runtime receiver declares a false candidate. Every fixture holds `Unrelated::X`, which
    # nothing reaches, so a search for "any constant named X" would fail it.
    describe "a literal const_get on self reaches the runtime receiver (#1878)" do
      def dead(files)
        report_for(files.merge("lib/z.rb" => "class Unrelated\n  class X; end\nend\n")).candidates.map(&:fqn)
      end

      it "reaches a subclass's constant from a singleton method and from self.class" do
        found = dead({ "lib/a.rb" => <<~RUBY, "lib/b.rb" => <<~RUBY2, "lib/main.rb" => "Base.x\nD.new.y\n" })
          class Base
            def self.x = const_get(:X1)
            def y = self.class.const_get(:X2)
          end
        RUBY
          class D < Base
            class X1; end
            class X2; end
          end
        RUBY2
        expect(found).to eq(%w[Unrelated Unrelated::X])
      end

      it "reaches an includer's constant from a module instance method" do
        found = dead({ "lib/a.rb" => "module Mix\n  def z = self.class.const_get(\"X3\")\nend\n",
                       "lib/b.rb" => "class K\n  include Mix\n  class X3; end\nend\n",
                       "lib/main.rb" => "K.new.z\n" })
        expect(found).to eq(%w[Unrelated Unrelated::X])
      end

      it "reaches an extender's constant from a module method, and a prepender's" do
        found = dead({ "lib/a.rb" => "module Ext\n  def w = const_get(:X4)\nend\nmodule Pre\n  " \
                                     "def v = self.class.const_get(:X5)\nend\n",
                       "lib/b.rb" => "class K\n  extend Ext\n  prepend Pre\n  class X4; end\n  " \
                                     "class X5; end\nend\n",
                       "lib/main.rb" => "K.w\n" })
        expect(found).to eq(%w[Unrelated Unrelated::X])
      end

      it "follows a subclass of a subclass and a module included through a module" do
        found = dead({ "lib/a.rb" => <<~RUBY, "lib/main.rb" => "Base.x\nOuterMix.w\n" })
          class Base
            def self.x = const_get(:Deep)
          end
          class Mid < Base; end
          class Leaf < Mid
            class Deep; end
          end
          module OuterMix
            def self.w = nil
            def u = self.class.const_get(:ViaMod)
          end
          module InnerMix
            include OuterMix
          end
          class Host
            include InnerMix
            class ViaMod; end
          end
        RUBY
        expect(found).to eq(%w[InnerMix Mid Unrelated Unrelated::X])
      end

      it "reaches the runtime receiver's constant as well as the enclosing declaration's own" do
        found = dead({ "lib/a.rb" => "class Base\n  class Both; end\n  def self.x = const_get(:Both)\nend\n" \
                                     "class Sub < Base\n  class Both; end\nend\n",
                       "lib/main.rb" => "Base.x\n" })
        expect(found).to eq(%w[Unrelated Unrelated::X])
      end

      it "searches a descendant's own mixins unless inherit is false" do
        fixture = lambda do |args|
          { "lib/a.rb" => "module Mix\n  class Shared; end\nend\nclass Base\n  " \
                          "def self.x = const_get(:Shared#{args})\nend\nclass Sub < Base\n  include Mix\nend\n",
            "lib/main.rb" => "Base.x\n" }
        end
        expect(dead(fixture.call(""))).to eq(%w[Sub Unrelated Unrelated::X])
        expect(dead(fixture.call(", false"))).to include("Mix::Shared")
      end

      it "reaches the subclass's constant with inherit = false and with a String name" do
        found = dead({ "lib/a.rb" => "class Base\n  def self.x = const_get(\"X1\", false)\nend\n" \
                                     "class Sub < Base\n  class X1; end\nend\n",
                       "lib/main.rb" => "Base.x\n" })
        expect(found).to eq(%w[Unrelated Unrelated::X])
      end

      it "reaches a namespaced literal declared under the runtime receiver" do
        found = dead({ "lib/a.rb" => "class Base\n  def self.x = const_get(\"Ns::Leaf\")\nend\n" \
                                     "class Sub < Base\n  module Ns\n    class Leaf; end\n  end\nend\n",
                       "lib/main.rb" => "Base.x\n" })
        expect(found).to eq(%w[Unrelated Unrelated::X])
      end

      it "does not search descendants for a call directly in a class body" do
        found = dead({ "lib/a.rb" => "class Base\n  const_get(:Own)\n  class Own; end\nend\n" \
                                     "class Sub < Base\n  class Own; end\nend\n",
                       "lib/main.rb" => "Base\n" })
        expect(found).to eq(%w[Sub Sub::Own Unrelated Unrelated::X])
      end

      it "still reports a constant on an unrelated class and a non-descendant" do
        found = dead({ "lib/a.rb" => "class Base\n  def self.x = const_get(:Mine)\nend\n" \
                                     "class Stranger\n  class Mine; end\nend\n",
                       "lib/main.rb" => "Base.x\n" })
        expect(found).to eq(%w[Stranger Stranger::Mine Unrelated Unrelated::X])
      end

      # A non-literal argument is no reference, but since #4067 it bounds what lies beneath the receiver and its
      # descendants, so `Sub::Q` is no longer a candidate.
      it "reads a non-literal argument as a bound over the descendants" do
        report = report_for({ "lib/a.rb" => "class Base\n  def self.x(n) = const_get(n)\nend\n" \
                                            "class Sub < Base\n  class Q; end\nend\n",
                              "lib/main.rb" => "Base.x(:Q)\n",
                              "lib/z.rb" => "class Unrelated\n  class X; end\nend\n" })
        expect(report.undecidable.map(&:fqn)).to eq(["Sub::Q"])
        expect(report.candidates.map(&:fqn)).to eq(%w[Sub Unrelated Unrelated::X])
      end
    end

    describe "a literal const_get inside an explicit eval block reaches its receiver (#1878)" do
      it "reads instance_eval, class_eval and module_eval on a constant at that constant" do
        found = report_for({ "lib/a.rb" => <<~RUBY, "lib/main.rb" => "Driver.go\n" }).candidates.map(&:fqn)
          class Other
            class E1; end
            class E2; end
            class E3; end
            class Sym; end
          end
          class Driver
            def self.go
              Other.instance_eval { const_get(:E1) }
              Other.class_eval { self.const_get("E2") }
              Other.module_eval do
                [1].each { const_get(:E3) }
              end
            end
          end
          class Unrelated
            class E1; end
          end
        RUBY
        expect(found).to eq(%w[Other::Sym Unrelated Unrelated::E1])
      end

      it "stops reading the eval receiver inside a def in the block" do
        found = report_for({ "lib/a.rb" => <<~RUBY, "lib/main.rb" => "Driver\n" }).candidates.map(&:fqn)
          class Other
            class Z; end
          end
          class Driver
            class Z; end
            Other.class_eval { def m = const_get(:Z) }
          end
        RUBY
        expect(found).to eq(%w[Other::Z])
      end

      # The block's `self` is `obj`, which may be `A` itself, so `A::E` is kept with every other `E` (#1946).
      it "keeps every same-named constant in a nested eval block on a computed receiver" do
        found = report_for({ "lib/a.rb" => <<~RUBY, "lib/main.rb" => "Driver.go\n" }).candidates.map(&:fqn)
          class A
            class E; end
            class Dead; end
          end
          class Driver
            class E; end
            def self.go(obj) = A.class_eval { obj.instance_eval { const_get(:E) } }
          end
        RUBY
        expect(found).to eq(%w[A::Dead])
      end

      it "does not widen an explicit eval receiver to its subclasses" do
        found = report_for({ "lib/a.rb" => <<~RUBY, "lib/main.rb" => "Driver.go\n" }).candidates.map(&:fqn)
          class Other
            class X; end
          end
          class Sub < Other
            class X; end
          end
          class Driver
            def self.go = Other.instance_eval { const_get(:X) }
          end
        RUBY
        expect(found).to eq(%w[Sub Sub::X])
      end

      it "keeps an inherit = false literal in an eval block off the top level" do
        found = report_for({ "lib/a.rb" => <<~RUBY, "lib/main.rb" => "Driver.go\n" }).candidates.map(&:fqn)
          class X; end
          class Other
            class X; end
          end
          class Driver
            def self.go = Other.instance_eval { const_get(:X, false) }
          end
        RUBY
        expect(found).to eq(%w[X])
      end

      it "widens a block in a class body (lambda, define_method) like a method" do
        found = report_for({ "lib/a.rb" => <<~RUBY, "lib/main.rb" => "Base.new.go\n" }).candidates.map(&:fqn)
          class Base
            define_method(:go) { self.class.const_get(:Blk) }
          end
          class Sub < Base
            class Blk; end
          end
        RUBY
        expect(found).to be_empty
      end

      it "reads an inherit = false literal at the eval receiver" do
        found = report_for({ "lib/a.rb" => <<~RUBY, "lib/main.rb" => "Driver.go\n" }).candidates.map(&:fqn)
          class Other
            class E4; end
          end
          class Driver
            class E4; end
            def self.go = Other.instance_eval { const_get(:E4, false) }
          end
        RUBY
        expect(found).to eq(%w[Driver::E4])
      end
    end

    # Issue #1946 — an ancestry written outside a declaration's own statements (`K.include(Mix)` in an initializer,
    # `K.send(:include, Mix)`, `K = Class.new(Base)`) and a method an eval block defines left a constant only the
    # runtime receiver declares a false candidate. Every fixture holds `Unrelated::Dead`, which nothing names, and
    # the precise ones a same-named `Stranger` constant, so a search for "any constant of that name" fails them.
    describe "a const_get on self follows ancestry written outside the declaration (#1946)" do
      def dead(files)
        report_for(files.merge("lib/z.rb" => "class Unrelated\n  class Dead; end\nend\n")).candidates.map(&:fqn)
      end

      let(:stranger) { "class Stranger\n  class X; end\nend\n" }

      it "follows K.include(Mix) written in another file" do
        found = dead({ "lib/mix.rb" => "module Mix\n  def m = self.class.const_get(:X)\nend\n",
                       "lib/k.rb" => "class K\n  class X; end\nend\n", "lib/s.rb" => stranger,
                       "config/initializers/mix.rb" => "K.include(Mix)\n", "lib/main.rb" => "K.new.m\n" })
        expect(found).to eq(%w[Stranger Stranger::X Unrelated Unrelated::Dead])
      end

      # The scan crashed on rigor's own tree (`String#to_sym` raises EncodingError for an invalid byte) once
      # #1946 read the first argument of every `send`.
      it "reads a send whose name literal is not valid in its encoding as no mixin" do
        found = dead({ "lib/a.rb" => "class K; end; K.send(\"\\xFF\", 1)\n" })
        expect(found).to eq(%w[Unrelated Unrelated::Dead])
      end

      it "follows the send, public_send and __send__ spellings of include, prepend and extend" do
        found = dead({ "lib/a.rb" => <<~RUBY, "lib/s.rb" => stranger, "lib/main.rb" => "K.new.m\nK.new.p\nK.e\n" })
          module Mix
            def m = self.class.const_get(:X)
          end
          module Pre
            def p = self.class.const_get(:P)
          end
          module Ext
            def e = const_get(:E)
          end
          class K
            class X; end
            class P; end
            class E; end
          end
          K.send(:include, Mix)
          K.public_send(:prepend, Pre)
          K.__send__("extend", Ext)
        RUBY
        expect(found).to eq(%w[Stranger Stranger::X Unrelated Unrelated::Dead])
      end

      it "follows K.extend(Ext) and every module of a multi-module include" do
        found = dead({ "lib/a.rb" => <<~RUBY, "lib/s.rb" => stranger, "lib/main.rb" => "K.e\nK.new.n\n" })
          module Ext
            def e = const_get(:X)
          end
          module Other; end
          module Mix
            def n = self.class.const_get(:N)
          end
          class K
            class X; end
            class N; end
          end
          K.extend(Ext)
          K.include(Other, Mix)
        RUBY
        expect(found).to eq(%w[Stranger Stranger::X Unrelated Unrelated::Dead])
      end

      it "follows an include in an eval block on K and one nested in a conditional" do
        found = dead({ "lib/a.rb" => <<~RUBY, "lib/s.rb" => stranger, "lib/main.rb" => "K.new.m\nJ.new.n\n" })
          module Mix
            def m = self.class.const_get(:X)
          end
          module Nix
            def n = self.class.const_get(:X)
          end
          class K
            class X; end
          end
          K.class_eval { include Mix }
          class J
            include Nix if RUBY_VERSION
            class X; end
          end
        RUBY
        expect(found).to eq(%w[Stranger Stranger::X Unrelated Unrelated::Dead])
      end

      it "follows K = Class.new(Base) reopened as class K" do
        found = dead({ "lib/a.rb" => "class Base\n  def y = self.class.const_get(:X)\nend\nK = Class.new(Base)\n",
                       "lib/b.rb" => "class K\n  class X; end\nend\n", "lib/s.rb" => stranger,
                       "lib/main.rb" => "K.new.y\n" })
        expect(found).to eq(%w[Stranger Stranger::X Unrelated Unrelated::Dead])
      end

      it "reads self.class in an instance method an eval block defines at the eval receiver" do
        found = dead({ "lib/a.rb" => <<~RUBY, "lib/s.rb" => stranger, "lib/main.rb" => "Other.new.m\nOther.s\n" })
          class Other
            class X; end
            class Y; end
            class W; end
          end
          Other.class_eval { def m = self.class.const_get(:X) }
          Other.instance_eval { def s = const_get(:Y) }
          Other.module_eval { define_method(:w) { self.class.const_get(:W) } }
        RUBY
        expect(found).to eq(%w[Stranger Stranger::X Unrelated Unrelated::Dead])
      end

      it "reaches a subclass's constant from a define_singleton_method block in an eval block" do
        found = dead({ "lib/a.rb" => <<~RUBY, "lib/s.rb" => stranger, "lib/main.rb" => "Sub.q\n" })
          class Other; end
          Other.class_eval { define_singleton_method(:q) { const_get(:X) } }
          class Sub < Other
            class X; end
          end
        RUBY
        expect(found).to eq(%w[Stranger Stranger::X Unrelated Unrelated::Dead])
      end

      it "reads a Class.new(Base) block in an eval block at the class it builds, not the eval receiver" do
        found = dead({ "lib/a.rb" => <<~RUBY, "lib/main.rb" => "H\n$h.go\n" })
          class Base
            class X; end
            class Y; end
          end
          class Other
            class X; end
          end
          Other.class_eval do
            H = Class.new(Base) { const_get(:X) }
            $h = Class.new(Base) { def self.go = const_get(:Y) }
          end
        RUBY
        expect(found).to eq(%w[Other::X Unrelated Unrelated::Dead])
      end

      it "keeps every same-named constant for an eval block on a local receiver" do
        found = dead({ "lib/a.rb" => <<~RUBY, "lib/main.rb" => "Driver.go\n" })
          class Other
            class X; end
          end
          class Driver
            def self.go
              k = Other
              k.class_eval { const_get(:X) }
            end
          end
        RUBY
        expect(found).to eq(%w[Unrelated Unrelated::Dead])
      end

      it "keeps every same-named constant for a module a local receiver includes" do
        found = dead({ "lib/a.rb" => <<~RUBY, "lib/main.rb" => "Driver.go\n" })
          module Mix
            def m = self.class.const_get(:X)
          end
          class Any
            class X; end
          end
          class Driver
            def self.go(k) = k.include(Mix)
          end
        RUBY
        expect(found).to eq(%w[Unrelated Unrelated::Dead])
      end

      it "keeps every same-named constant for a module included where self is unknown" do
        found = dead({ "lib/a.rb" => <<~RUBY, "lib/main.rb" => "Host\n" })
          module Mix
            def m = self.class.const_get(:X)
          end
          class Any
            class X; end
          end
          class Host
            configure { include Mix }
          end
        RUBY
        expect(found).to eq(%w[Unrelated Unrelated::Dead])
      end

      it "keeps every same-named constant for a class that includes a computed module" do
        found = dead({ "lib/a.rb" => <<~RUBY, "lib/main.rb" => "K.y\n" })
          module Mix
            class Y; end
          end
          class K
            def self.y = const_get(:Y)
          end
          K.include([Mix].first)
        RUBY
        expect(found).to eq(%w[Unrelated Unrelated::Dead])
      end

      # `self` in a mixin argument is the module the call is written in, not the receiver; nothing names `Mix`
      # itself, so it stays a candidate.
      it "reads a self argument as the module the call is written in" do
        main = "Foo.new.m\nBar.new.n\nBaz.e\nFoo.w\n"
        found = dead({ "lib/a.rb" => <<~RUBY, "lib/s.rb" => stranger, "lib/main.rb" => main })
          class Foo
            class X; end
            def self.w = const_get(:W)
          end
          class Lone; class W; end; end
          class Bar; class X; end; end
          class Baz; class X; end; end
          module Mix
            def m = self.class.const_get(:X)
            Foo.include(self)
          end
          module Nix
            def n = self.class.const_get(:X)
            Bar.send :include, self
          end
          module Ext
            def e = const_get(:X)
            Baz.extend(self)
          end
        RUBY
        expect(found).to eq(%w[Ext Lone Lone::W Mix Nix Stranger Stranger::X Unrelated Unrelated::Dead])
      end

      it "keeps every same-named constant for a class body that includes a computed module" do
        found = dead({ "lib/a.rb" => <<~RUBY, "lib/main.rb" => "Foo.new.m\n" })
          module Mods
            module A
              class X; end
            end
            def self.pick = A
          end
          class Foo
            include Mods.pick
            def m = self.class.const_get(:X)
          end
        RUBY
        expect(found).to eq(%w[Unrelated Unrelated::Dead])
      end

      it "searches a class with a computed ancestor as a descendant of any module" do
        found = dead({ "lib/a.rb" => <<~RUBY, "lib/s.rb" => stranger, "lib/main.rb" => "Foo.new.m\n" })
          module Mix
            def m = self.class.const_get(:X)
          end
          MODS = [Mix].freeze
          class Foo
            class X; end
          end
          Foo.include(MODS.first)
        RUBY
        expect(found).to eq(%w[Stranger Stranger::X Unrelated Unrelated::Dead])
      end

      it "follows every module of a class body's multi-module include" do
        found = dead({ "lib/a.rb" => <<~RUBY, "lib/s.rb" => stranger, "lib/main.rb" => "Foo.new.m\n" })
          module M1; end
          module M2
            def m = self.class.const_get(:X)
          end
          class Foo
            include M1, M2
            class X; end
          end
        RUBY
        expect(found).to eq(%w[Stranger Stranger::X Unrelated Unrelated::Dead])
      end

      it "resolves a receiver-form include's receiver in the nesting it is written in" do
        found = dead({ "lib/a.rb" => <<~RUBY, "lib/s.rb" => stranger, "lib/main.rb" => "App::Foo.new.m\nCm\n" })
          module Cm
            def m = self.class.const_get(:X)
          end
          module App
            class Foo
              class X; end
            end
            Foo.include(Cm)
          end
        RUBY
        expect(found).to eq(%w[Stranger Stranger::X Unrelated Unrelated::Dead])
      end

      {
        "a Class.new block" => "K = Class.new(Base) { include Mix }\nclass K\n  class X; end\nend\nK.new.m\n",
        "a Struct.new block" => "K = Struct.new(:a) do\n  include Mix\nend\nclass K\n  class X; end\nend\nK.new(1).m\n",
        "a singleton method" => "class K\n  def self.setup = include(Mix)\n  class X; end\nend\nK.setup\nK.new.m\n",
        "a block on a computed receiver" => "class K\n  class X; end\nend\n[K].each { |k| k.include(Mix) }\nK.new.m\n"
      }.each do |where, source|
        it "keeps every same-named constant for the included module's own const_get in #{where}" do
          mix = "class Base; end\nmodule Mix\n  def m = self.class.const_get(:X)\nend\n"
          found = dead({ "lib/a.rb" => mix + source,
                         "lib/main.rb" => "Base\n" })
          expect(found).to eq(%w[Unrelated Unrelated::Dead])
        end
      end

      it "follows an include on a constant receiver the project does not declare" do
        found = dead({ "lib/a.rb" => <<~RUBY, "lib/s.rb" => stranger, "lib/main.rb" => "Gem::Thing.new.m\n" })
          module Mix
            def m = self.class.const_get(:X)
          end
          class Gem::Thing::X; end
          Gem::Thing.include(Mix)
        RUBY
        expect(found).to eq(%w[Stranger Stranger::X Unrelated Unrelated::Dead])
      end
    end

    describe "an interpolated const_get searches the receiver's ancestors (#1761)" do
      let(:family) do
        <<~RUBY
          class Mom
            class ZX; end
          end
          module Mixin
            class ZY; end
          end
          class Kid < Mom
            include Mixin
          end
          class Other
            class ZW; end
          end
        RUBY
      end

      it "taints the superclass and mixin namespaces by default" do
        report = report_for({ "lib/a.rb" => family, "lib/main.rb" => "Kid.const_get(\"Z\#{ARGV.first}\")\n" })
        expect(report.undecidable.map(&:fqn)).to contain_exactly("Mom::ZX", "Mixin::ZY")
        expect(report.candidates.map(&:fqn)).to include("Other::ZW")
      end

      it "taints only the receiver with inherit = false" do
        report = report_for({ "lib/a.rb" => family,
                              "lib/main.rb" => "Kid.const_get(\"Z\#{ARGV.first}\", false)\n" })
        expect(report.undecidable).to be_empty
        expect(report.candidates.map(&:fqn)).to include("Mom::ZX", "Mixin::ZY")
      end

      it "reads an interpolated symbol and a frozen interpolated string the same way" do
        report = report_for({ "lib/a.rb" => <<~RUBY, "lib/main.rb" => "Reg.go(1)\n" })
          class Reg
            class SAlpha; end
            class VAlpha; end
            class Other; end
            def self.go(x)
              const_get(:"S\#{x}", false)
              name = "V\#{x}".freeze
              const_get(name, false)
            end
          end
        RUBY
        expect(report.undecidable.map(&:fqn)).to contain_exactly("Reg::SAlpha", "Reg::VAlpha")
        expect(report.candidates.map(&:fqn)).to eq(["Reg::Other"])
      end
    end
  end

  # A byte sequence that is not valid UTF-8 cannot be a constant name. Carrying one forward crashed the whole
  # run on the first `String#sub` downstream — `rigor unused` on Rigor's own repository, which vendors a CRuby
  # checkout containing deliberately ill-encoded encoding fixtures.
  describe "ill-encoded source" do
    # The real shape, taken from the file that crashed the run: a magic encoding comment makes Prism parse
    # SUCCESSFULLY and hand back an `unescaped` string tagged Big5 / ISO-8859-9 whose bytes are not valid
    # UTF-8. A source that merely fails to parse would not reproduce this — the scan already contributes
    # nothing for those.
    let(:ill_encoded) do
      (+"# encoding: big5\nx = \"\xA7\xA6\".constantize\n").force_encoding(Encoding::ASCII_8BIT)
    end

    it "parses, and contributes no dynamic use rather than raising" do
      result = nil
      expect { result = Rigor::Analysis::Reachability::Scan.call(path: "lib/a.rb", source: ill_encoded) }
        .not_to raise_error
      expect(result).not_to be_nil # the premise: this source DOES parse
      expect(result.dynamic_uses).to eq([])
    end

    # The control: a well-formed literal in the same position must still be recorded, or the guard above would
    # be indistinguishable from dropping every literal `constantize`.
    it "still records a well-formed literal constantize" do
      result = Rigor::Analysis::Reachability::Scan.call(path: "lib/a.rb", source: %(x = "Target".constantize\n))
      expect(result.dynamic_uses.map(&:name)).to eq(["Target"])
    end
  end

  describe "meta-new declarations" do
    it "treats a constant assigned Class.new / Data.define as a declaration" do
      found = candidates({ "lib/a.rb" => "class Root\nend\n",
                           "lib/b.rb" => "Shape = Data.define(:x)\nMade = Class.new(StandardError)\n" },
                         roots: ["Root"])
      expect(found).to include("Shape", "Made")
    end
  end

  # Issue #373 — a class must not root itself through its own signature. The scan records a name as written
  # with its nesting; hand-building the qualified form instead produced `SignageResource::Alba::Resource`,
  # which `resolve` peels to its owner (a reference to a member is a reference to its owner) and so rooted
  # `SignageResource`. On the project where this was found it hid three genuinely dead classes.
  describe "signature references do not root their own declaration" do
    it "leaves a class declared only in its own signature as a candidate" do
      source = Rigor::Analysis::Reachability::Scan.call(
        path: "app/resources/signage_resource.rb",
        source: "class SignageResource\n  include Alba::Resource\nend\n"
      )
      root = Rigor::Analysis::Reachability::Scan.call(path: "lib/root.rb", source: "class Root\nend\n")
      signature = Rigor::Analysis::Reachability::SignatureScan.call(
        File.join(__dir__, "..", "..", "fixtures", "signage_resource.rbs")
      )

      report = Rigor::Analysis::Reachability::Graph.new(
        declarations: source.declarations + root.declarations,
        references: source.references + root.references + signature,
        root_fqns: ["Root"]
      ).report

      expect(report.candidates.map(&:fqn)).to include("SignageResource")
    end
  end

  # Issue #1720 — a superclass (or a meta-new rvalue's argument) is part of the subclass's declaration, so the
  # edge to the base leaves the SUBCLASS. Crediting the enclosing scope instead left a base nested in a module
  # that is never reached itself unreachable, and rooted a top-level base even when every subclass was dead.
  describe "a superclass reference is credited to the subclass (#1720)" do
    # `declared:` mirrors `rigor unused`'s split: declarations come from `paths:` only, references from every
    # file. Defaults to every file declaring.
    def report_for(files, roots: [], declared: files.keys)
      decls = []
      refs = []
      uses = []
      files.each do |path, source|
        result = Rigor::Analysis::Reachability::Scan.call(path: path, source: source)
        raise "fixture #{path} did not parse" if result.nil?

        decls.concat(result.declarations) if declared.include?(path)
        refs.concat(result.references)
        uses.concat(result.dynamic_uses)
      end
      Rigor::Analysis::Reachability::Graph.new(declarations: decls, references: refs, root_fqns: roots,
                                               dynamic_uses: uses).report
    end

    let(:hierarchy) do
      <<~RUBY
        class Base; end
        class Child < Base; end

        module Outer
          class OBase; end
          class OChild < OBase; end
        end
      RUBY
    end

    it "reaches a base nested in a namespace through its reachable subclass" do
      report = report_for({ "lib/a.rb" => hierarchy, "lib/main.rb" => "Child.new\nOuter::OChild.new\n" })
      expect(report.candidates.map(&:fqn)).to be_empty
    end

    it "reports a top-level base whose only subclass is dead" do
      report = report_for({ "lib/a.rb" => hierarchy, "lib/main.rb" => "Outer::OChild.new\n" })
      expect(report.candidates.map(&:fqn)).to eq(%w[Base Child])
    end

    it "reports a nested base whose only subclass is dead" do
      report = report_for({ "lib/a.rb" => hierarchy, "lib/main.rb" => "Child.new\n" })
      expect(report.candidates.map(&:fqn)).to eq(%w[Outer Outer::OBase Outer::OChild])
    end

    it "resolves the superclass against the outer nesting, not the subclass's body" do
      result = Rigor::Analysis::Reachability::Scan.call(path: "lib/a.rb", source: hierarchy)
      superclass = result.references.find { |ref| ref.as_written == "OBase" }
      expect([superclass.from, superclass.nesting]).to eq(["Outer::OChild", ["Outer"]])
    end

    it "credits a meta-new rvalue's arguments and block to the declared constant" do
      source = <<~RUBY
        class LiveBase; end
        class DeadBase; end
        class Helper; end
        module Ns
          Live = Class.new(LiveBase) do
            def go = Helper.new
          end
          Dead = Class.new(DeadBase)
        end
      RUBY
      report = report_for({ "lib/a.rb" => source, "lib/main.rb" => "Ns::Live.new\n" })
      expect(report.candidates.map(&:fqn)).to eq(%w[DeadBase Ns::Dead])
    end

    it "does not leak a meta-new credit into a class declared inside its block" do
      result = Rigor::Analysis::Reachability::Scan.call(path: "lib/a.rb", source: <<~RUBY)
        Made = Class.new do
          class Inner
            def go = Target.new
          end
        end
      RUBY
      expect(result.references.find { |ref| ref.as_written == "Target" }.from).to eq("Inner")
    end

    it "reaches a base named by any one opening of a reopened subclass" do
      report = report_for({ "lib/a.rb" => "class Base; end\nclass Child < Base; end\n",
                            "lib/b.rb" => "class Child\n  def go = 1\nend\n",
                            "lib/main.rb" => "Child.new\n" })
      expect(report.candidates.map(&:fqn)).to be_empty
    end

    # A subclass declared outside `paths:` is not a node, so its liveness cannot be judged; its superclass
    # reference counts as file-level code of the spec (#1732), keeping the test-only answer it had before.
    it "keeps a base subclassed only by an undeclared spec class test-reachable" do
      report = report_for({ "lib/base.rb" => "class Base; end\nclass Root; end\n",
                            "spec/support/fake.rb" => "class FakeBase < Base; end\n" },
                          roots: ["Root"], declared: ["lib/base.rb"])
      expect(report.candidates.map(&:fqn)).to be_empty
      expect(report.test_only.map(&:fqn)).to eq(["Base"])
    end

    # A base whose only subclass cannot be decided cannot be decided either: listing it as a definite
    # candidate invites deleting the base of a class that may be live.
    it "demotes the base of an undecidable subclass to undecidable, naming the subclass" do
      report = report_for({ "lib/a.rb" => "class Base; end\nclass Sub < Base; end\n",
                            "lib/m.rb" => "\"Sub\#{ARGV.first}\".constantize\n" })
      expect(report.candidates.map(&:fqn)).to be_empty
      expect(report.undecidable.to_h { [it.fqn, it.reason] })
        .to include("Sub" => a_string_including("constantize"),
                    "Base" => "reachable from Sub, which cannot be decided")
    end

    it "still reports a base that only a dead subclass names when another class is undecidable" do
      report = report_for({ "lib/a.rb" => "class Base; end\nclass Dead < Base; end\nclass Other; end\n",
                            "lib/m.rb" => "\"Other\#{ARGV.first}\".constantize\n" })
      expect(report.candidates.map(&:fqn)).to eq(%w[Base Dead])
    end

    # Ruby reads the superclass before `Api::User` exists, so `User` there is `::User`.
    it "never resolves a superclass to the subclass it declares" do
      report = report_for({ "lib/a.rb" => "class User; end\nmodule Api\n  class User < User; end\nend\n",
                            "lib/m.rb" => "Api::User.new\n" })
      expect(report.candidates.map(&:fqn)).to be_empty
    end

    it "keeps the role of the subclass's file on the superclass edge" do
      report = report_for({ "lib/a.rb" => "class Base; end\nclass Child < Base; end\n",
                            "spec/child_spec.rb" => "Child.new\n" })
      expect(report.candidates.map(&:fqn)).to be_empty
      expect(report.test_only.map(&:fqn)).to eq(%w[Base Child])
    end
  end

  # Issue #1733 — a superclass that is a call rather than a constant names constants in its receiver and
  # arguments. Only a constant superclass was ever read, so those were never recorded and every one of them
  # was a false candidate.
  describe "a non-constant superclass expression is walked (#1733)" do
    def report_for(files, roots: [])
      decls = []
      refs = []
      files.each do |path, source|
        result = Rigor::Analysis::Reachability::Scan.call(path: path, source: source)
        raise "fixture #{path} did not parse" if result.nil?

        decls.concat(result.declarations)
        refs.concat(result.references)
      end
      Rigor::Analysis::Reachability::Graph.new(declarations: decls, references: refs, root_fqns: roots).report
    end

    {
      "DelegateClass(Foo)" => "class Foo; end\nclass Sub < DelegateClass(Foo); end\n",
      "Struct.new(:a, Foo::X)" => "module Foo\n  X = 1\nend\nclass Sub < Struct.new(:a, Foo::X); end\n",
      "ActiveRecord::Migration[7.1]" => "module ActiveRecord\n  class Migration; end\nend\n" \
                                        "class Sub < ActiveRecord::Migration[7.1]; end\n"
    }.each do |superclass, source|
      it "reaches what `#{superclass}` names through its reachable subclass" do
        report = report_for({ "lib/a.rb" => source, "lib/main.rb" => "Sub.new\n" })
        expect(report.candidates.map(&:fqn)).to be_empty
      end
    end

    # The edge leaves the subclass, as a constant superclass's does (#1720): a dead subclass leaves what its
    # superclass expression names dead too, rather than rooting it from the enclosing scope.
    it "credits the superclass expression to the subclass" do
      report = report_for({ "lib/a.rb" => "class Foo; end\nclass Sub < DelegateClass(Foo); end\n",
                            "lib/main.rb" => "1\n" })
      expect(report.candidates.map(&:fqn)).to eq(%w[Foo Sub])
    end

    # The GitLab shape `< ::Gitlab::Database::Migration[2.2]::MigrationRecord`: a constant path on a computed
    # base names nothing resolvable, but the call it hangs from does.
    it "walks the computed base of a constant-path superclass" do
      report = report_for({ "lib/a.rb" => "class Mig\n  def self.[](v) = self\n  class Rec; end\nend\n" \
                                          "class UsesMig < Mig[2.2]::Rec; end\n",
                            "lib/main.rb" => "UsesMig.new\n" })
      expect(report.candidates.map(&:fqn)).not_to include("Mig")
    end

    it "resolves the superclass expression against the outer nesting" do
      result = Rigor::Analysis::Reachability::Scan.call(path: "lib/a.rb", source: <<~RUBY)
        module Outer
          class Sub < DelegateClass(Inner); end
        end
      RUBY
      ref = result.references.find { |r| r.as_written == "Inner" }
      expect([ref.from, ref.nesting]).to eq(["Outer::Sub", ["Outer"]])
    end
  end

  # Issue #1732 — a reference written inside a class body declared OUTSIDE `paths:` (an initializer, the
  # Rails `Application`, a spec helper) or in a reopened gem class names a scope that is not a node, so the
  # walk can never start from it. It counts as file-level code of its own file instead, in that file's role.
  describe "a reference from a class that is not an owned node is file-level (#1732)" do
    def report_for(files, declared:, roots: [], foreign: ->(_fqn) { false })
      decls = []
      shadows = []
      refs = []
      uses = []
      files.each do |path, source|
        result = Rigor::Analysis::Reachability::Scan.call(path: path, source: source)
        raise "fixture #{path} did not parse" if result.nil?

        (declared.include?(path) ? decls : shadows).concat(result.declarations)
        refs.concat(result.references)
        uses.concat(result.dynamic_uses)
      end
      Rigor::Analysis::Reachability::Graph.new(declarations: decls, references: refs, root_fqns: roots,
                                               dynamic_uses: uses, shadows: shadows, foreign: foreign).report
    end

    it "keeps a class used from an initializer's class body live in production" do
      report = report_for({ "app/services/svc.rb" => "class Svc; end
class Dead; end
",
                            "config/initializers/mw.rb" => "class Mw\n  def call = Svc.new\nend\n" },
                          declared: ["app/services/svc.rb"])
      expect(report.candidates.map(&:fqn)).to eq(["Dead"])
      expect(report.test_only).to be_empty
    end

    it "keeps a middleware named in config/application.rb's Application body live in production" do
      application = <<~RUBY
        module MyApp
          class Application < Rails::Application
            config.middleware.use MyMw
          end
        end
      RUBY
      report = report_for({ "lib/my_mw.rb" => "class MyMw; end\n", "config/application.rb" => application },
                          declared: ["lib/my_mw.rb"])
      expect(report.candidates.map(&:fqn)).to be_empty
      expect(report.test_only).to be_empty
    end

    it "keeps a base subclassed only by a nested spec class test-reachable" do
      report = report_for({ "lib/outer.rb" => "module Outer\n  class OBase; end\nend\nclass Root; end\n",
                            "spec/support/fake.rb" => "module Outer\n  class Fake < OBase; end\nend\n" },
                          declared: ["lib/outer.rb"], roots: ["Root"])
      expect(report.candidates.map(&:fqn)).to be_empty
      # `Outer` wraps nothing production reaches, so it is listed with its member (S2 below).
      expect(report.test_only.map(&:fqn)).to eq(%w[Outer Outer::OBase])
    end

    it "keeps a class used from a spec helper's method body test-reachable, not production" do
      helper = "module Helpers\n  class Fake\n    def go = Svc.new\n  end\nend\n"
      report = report_for({ "lib/svc.rb" => "class Svc; end\n", "spec/support/helper.rb" => helper },
                          declared: ["lib/svc.rb"])
      expect(report.candidates.map(&:fqn)).to be_empty
      expect(report.test_only.map(&:fqn)).to eq(["Svc"])
    end

    it "treats a reopened gem class inside paths as file-level code" do
      report = report_for({ "lib/ext.rb" => "class String\n  def to_svc = Svc.new\nend\nclass Svc; end\n" },
                          declared: ["lib/ext.rb"], foreign: ->(fqn) { fqn == "String" })
      expect(report.candidates.map(&:fqn)).to be_empty
    end

    # Test classes now contribute their references, so a test naming a namespace's own constant reaches the
    # namespace; one whose members production reaches is not "dead production code with a live test".
    it "does not report a namespace with a production-reachable member as test-only" do
      report = report_for({ "lib/ns.rb" => "module Ns\n  CONST = 1\n  class Live; end\nend\n",
                            "lib/main.rb" => "Ns::Live.new\n",
                            "test/ns_test.rb" => "class NsTest\n  def test_it = Ns::CONST\nend\n" },
                          declared: ["lib/ns.rb", "lib/main.rb"])
      expect(report.candidates.map(&:fqn)).to be_empty
      expect(report.test_only).to be_empty
    end

    # A spec class naming `Mid::Error` hides `Mid` as a namespace; the undecidable evidence from the worker
    # must still reach the service `Mid` calls rather than leaving it "reachable only from tests".
    it "spreads undecidable through a class hidden as a namespace" do
      lib = <<~RUBY
        class Worker
          def go = Mid.new
        end
        class Mid
          class Error < StandardError; end
          def go = Leaf.new
        end
        class Leaf; end
      RUBY
      report = report_for({ "lib/a.rb" => lib,
                            "lib/m.rb" => "\"Worker\#{ARGV.first}\".constantize\n",
                            "spec/mid_spec.rb" => "class MidSpec\n  def go = [Mid::Error, Leaf]\nend\n" },
                          declared: ["lib/a.rb", "lib/m.rb"])
      expect(report.test_only.map(&:fqn)).to eq(["Mid::Error"])
      expect(report.undecidable.to_h { [it.fqn, it.reason] })
        .to include("Leaf" => "reachable from Mid, which cannot be decided")
    end

    # The same when production names `Mid::Error` and a spec names `Mid`: `Mid` is hidden as a live
    # namespace rather than listed test-only, and the evidence must still pass through it.
    it "spreads undecidable through a test-reached class with a production-reachable member" do
      lib = <<~RUBY
        class Worker
          def go = Mid.new
        end
        class Mid
          class Error < StandardError; end
          def go = Leaf.new
        end
        class Leaf; end
      RUBY
      report = report_for({ "lib/a.rb" => lib,
                            "lib/m.rb" => "\"Worker\#{ARGV.first}\".constantize\nMid::Error\n",
                            "spec/mid_spec.rb" => "class MidSpec\n  def go = [Mid, Leaf]\nend\n" },
                          declared: ["lib/a.rb", "lib/m.rb"])
      expect(report.test_only).to be_empty
      expect(report.undecidable.to_h { [it.fqn, it.reason] })
        .to include("Leaf" => "reachable from Mid, which cannot be decided")
    end

    # A namespace is excused only by a member production reaches. One whose members only tests reach is dead
    # production code with them, and must not vanish from every bucket.
    it "lists a namespace whose members only tests reach as test-only" do
      report = report_for({ "lib/foo.rb" => "module Foo\n  def self.run = 1\n  class Bar; end\nend\n",
                            "test/foo_test.rb" => "class FooTest < Minitest::Test\n  def t = Foo::Bar.new\nend\n" },
                          declared: ["lib/foo.rb"])
      expect(report.candidates).to be_empty
      expect(report.test_only.map(&:fqn)).to eq(%w[Foo Foo::Bar])
    end

    # #1751 — a class-body reference from an end-to-end tree outside paths: is test evidence; the same
    # reference from a tooling tree stays production, because deleting the class breaks the tooling.
    it "reads a qa/ class-body reference as test evidence and a tooling one as production" do
      report = report_for({ "lib/e2e_only.rb" => "class E2eOnly; end\n",
                            "lib/tool_only.rb" => "class ToolOnly; end\n",
                            "qa/page.rb" => "class Page\n  E2eOnly.new\nend\n",
                            "rubocop/cop.rb" => "class Cop\n  ToolOnly.new\nend\n" },
                          declared: ["lib/e2e_only.rb", "lib/tool_only.rb"])
      expect(report.test_only.map(&:fqn)).to eq(["E2eOnly"])
      expect(report.candidates.map(&:fqn)).not_to include("ToolOnly")
    end

    it "keeps a tainted namespace whose members only tests reach undecidable" do
      report = report_for({ "lib/fmt.rb" => "module Fmt\n  class Textile; end\nend\n",
                            "lib/use.rb" => "\"Fmt::\#{ARGV.first}\".constantize\n",
                            "test/t_test.rb" => "class TTest\n  def t = Fmt::Textile\nend\n" },
                          declared: ["lib/fmt.rb", "lib/use.rb"])
      expect(report.test_only).to be_empty
      expect(report.undecidable.map(&:fqn)).to contain_exactly("Fmt", "Fmt::Textile")
    end

    it "still hides a namespace with a member production reaches" do
      report = report_for({ "lib/foo.rb" => "module Foo\n  class Bar; end\n  class Baz; end\nend\n",
                            "lib/main.rb" => "Foo::Bar.new\n",
                            "test/foo_test.rb" => "class FooTest\n  def test_it = Foo::Baz.new\nend\n" },
                          declared: ["lib/foo.rb", "lib/main.rb"])
      expect(report.candidates).to be_empty
      expect(report.test_only.map(&:fqn)).to eq(["Foo::Baz"])
    end

    # A migration's local model stub is what its own body names, as in Ruby; rooting the app's dead model of
    # the same name instead would hide it.
    it "resolves a name to a class its own file declares outside paths first" do
      migration = <<~RUBY
        class Drop < ActiveRecord::Migration[7.0]
          class LegacyThing < ActiveRecord::Base; end
          def up = LegacyThing.delete_all
        end
      RUBY
      report = report_for({ "app/models/legacy_thing.rb" => "class LegacyThing < ApplicationRecord; end\n",
                            "db/migrate/1_drop.rb" => migration },
                          declared: ["app/models/legacy_thing.rb"])
      expect(report.candidates.map(&:fqn)).to eq(["LegacyThing"])
    end

    it "resolves a spec helper's sibling to the helper's own file, not to a same-named app class" do
      helper = "module H\n  class Formatter; end\n  class Fake\n    def x = Formatter.new\n  end\nend\n"
      report = report_for({ "app/fmt.rb" => "class Formatter; end\n", "spec/support/h.rb" => helper },
                          declared: ["app/fmt.rb"])
      expect(report.candidates.map(&:fqn)).to eq(["Formatter"])
      expect(report.test_only).to be_empty
    end

    # A spec support stub is loaded with the specs only, so it must not shadow another file's reference.
    it "does not let another file's outside-paths declaration shadow a reference" do
      report = report_for({ "app/user.rb" => "class User; end\n",
                            "spec/support/stub.rb" => "module Admin\n  class User; end\nend\n",
                            "config/initializers/admin.rb" => "module Admin\n  def self.go = User.new\nend\n" },
                          declared: ["app/user.rb"])
      expect(report.candidates).to be_empty
      expect(report.test_only).to be_empty
    end

    # The fallback is only for scopes that are not nodes: an owned class's body still credits the class, so a
    # dead owned class keeps what it names dead.
    it "still credits an owned class reopened outside paths to that class" do
      report = report_for({ "lib/a.rb" => "class Owned; end\nclass Svc; end\n",
                            "config/initializers/owned.rb" => "class Owned\n  def go = Svc.new\nend\n" },
                          declared: ["lib/a.rb"])
      expect(report.candidates.map(&:fqn)).to eq(%w[Owned Svc])
    end
  end
end
