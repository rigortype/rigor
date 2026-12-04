# frozen_string_literal: true

require "tmpdir"
require_relative "../../support/definition_witness_fixtures"
require_relative "../../support/references_ledger_project"

# Issue #3567 (ADR-136 WD3) — reverse ancestry over the fold, and the open includer set.
RSpec.describe Rigor::References::ReverseAncestry do
  def ancestry(source)
    project = ReferencesLedgerProject.new("a.rb" => source)
    project.run do
      mixins = [Rigor::References::MixinScan.scan(source)]
      [described_class.new(project.scope, mixins), project.scope]
    end
  ensure
    project&.remove
  end

  it "inverts every chain: subclasses, includers and prependers, and the class objects that extend a module" do
    found, = ancestry(<<~RUBY)
      module M; def m = 1; end
      module N; include M; def n = 1; end
      class Base; include N; end
      class Leaf < Base; end
      class Other; prepend M; end
      class Ext; extend M; end
    RUBY

    expect(found.descendants("M", :instance)).to contain_exactly(
      ["N", :instance], ["Base", :instance], ["Leaf", :instance], ["Other", :instance], ["Ext", :singleton]
    )
    expect(found.descendants("Base", :singleton)).to eq([["Leaf", :singleton]])
    expect(found.descendants("Leaf", :instance)).to eq([])
  end

  describe "the open includer set" do
    it "is open for an object-extended module and one a mixin off a constant names, and closed otherwise" do
      found, = ancestry(<<~RUBY)
        module Extended; end
        module Prepended; end
        module Closed; end
        class C; include Closed; end
        item = C.new
        item.extend(Extended)
        [C].each { |k| k.prepend(Prepended) }
      RUBY

      expect(%w[Extended Prepended Closed C].map { |name| found.open?(name) }).to eq([true, true, false, false])
    end

    it "is open for every module once some mixin's argument could be any module" do
      found, = ancestry("module A; end\nmodule B; end\nclass C; include(*MODS); end\n")

      expect([found.anywhere?, found.open?("A"), found.open?("B")]).to eq([true, true, true])
    end
  end

  # ADR-136 WD3, "One fact, one reader": definition decides "the set of mixins is unknown" from the hook entries and
  # the "?" mark, and R3 decides "the includer set is open" from the mixin calls. Until #143's off-chain candidates
  # read R3's reader, the two agree on the definition red team's fixtures: the modules beside the candidate set
  # (unnamed and object-extended) are the project modules that record the name and whose includer set is open.
  describe "agreeing with the definition reader" do
    DefinitionWitnessFixtures::RED_TEAM.select { |fixture| %w[h5 h6 h7 h7b ty2_extend].include?(fixture.id) }
                                       .each do |fixture|
      it "names the same modules for #{fixture.id}" do
        Dir.mktmpdir("rigor-references-dual-reader-") do |dir|
          project = ReferencesLedgerProject.new(fixture.files, dir: File.realpath(dir))
          readers = project.run do
            definers = Rigor::Reflection.method_definers(fixture.klass, fixture.name, kind: fixture.side,
                                                                                      scope: project.scope)
            set = definers.candidate_set
            mixins = fixture.files.values.map { |source| Rigor::References::MixinScan.scan(source) }
            found = described_class.new(project.scope, mixins)
            open = found.project_names.select do |owner|
              found.open?(owner) && (project.scope.user_def_for(owner, fixture.name) ||
                                     project.scope.discovered_method?(owner, fixture.name, :instance))
            end
            [(set.unnamed + set.extended).uniq.sort, open.sort]
          end

          expect(readers.first).not_to be_empty
          expect(readers.last).to eq(readers.first)
        end
      end
    end
  end
end
