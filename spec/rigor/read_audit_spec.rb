# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "tmpdir"
require "open3"
require "rigor/read_audit/report"

# ADR-134 slice S2 — the read audit as a barrier: with it on, a run answers what it answers with it off, every read of
# a cross-file discovery table is a row of the reader's window, and the report sets those rows against the ADR-46
# edges the same window filed.
RSpec.describe Rigor::ReadAudit, type: :runner do
  let(:tmp) { File.realpath(Dir.mktmpdir("rigor-read-audit-")) }
  let(:recorder) { Rigor::Analysis::DependencyRecorder }
  let(:view_class) { Rigor::Scope::DiscoveryView }
  # `b.rb` calls a top-level def of `a.rb`: the def-slot read is the only reason `b.rb` holds an edge to `a.rb`.
  let(:toplevel) { write("a.rb" => "def helper = 1\n", "b.rb" => "Rigor::Testing.dump_type(helper)\n") }
  let(:helper_row) { [:discovered_def_nodes, "<toplevel>", :helper] }

  around { |example| Dir.chdir(tmp) { example.run } }

  after { FileUtils.remove_entry(tmp) }

  def write(files)
    files.map do |name, body|
      File.write(File.join(tmp, name), body)
      name
    end.sort
  end

  # `[diagnostic rows, {consumer => [sources, missing]}]` of one recording run over `paths`.
  def run(paths)
    runner = Rigor::Analysis::Runner.new(configuration: Rigor::Configuration.new("paths" => paths),
                                         cache_store: nil, record_dependencies: true)
    rows = guarded_run(runner, paths).diagnostics.map { |d| [d.path, d.line, d.rule, d.message] }
    [rows, runner.file_dependencies.transform_values { |record| [record.sources.sort, record.missing.sort] }]
  end

  # The same run with the audit on: `[answer, log, report]`.
  def audited(paths, **)
    answer = nil
    log = described_class.audit(**) { answer = run(paths) }
    [answer, log, Rigor::ReadAudit::Report.new(log, Rigor::ReadAudit::Contributors.build(paths))]
  end

  def coverage_of(report, consumer, row)
    report.rows.find { |r| r.consumer == consumer && [r.member, r.key, r.inner] == row }&.coverage
  end

  describe "the switch" do
    it "is off by default, and a reader then answers the table itself" do
      expect(described_class.enabled?).to be(false)
      expect(Rigor::Scope::DiscoveryIndex::EMPTY.discovered_classes).to be_a(Hash)
    end

    # The switch is read while `rigor/read_audit` loads, which is before the files the audit hooks into are loaded.
    it "turns the audit on from the environment, in a process that then runs a check" do
      File.write(File.join(tmp, "a.rb"), "class Box\n  def fill\n    @value = 1\n  end\nend\n")
      script = <<~RUBY
        require "rigor"
        runner = Rigor::Analysis::Runner.new(configuration: Rigor::Configuration.new("paths" => ["a.rb"]),
                                             cache_store: nil, record_dependencies: true, workers: 0)
        runner.run(["a.rb"])
        window = Rigor::ReadAudit.log.windows.fetch("a.rb")
        print [Rigor::ReadAudit.enabled?, window.builder_rows.key?(:class_ivars)].inspect
      RUBY
      lib = File.expand_path("../../lib", __dir__)
      output, status = Open3.capture2e({ "RIGOR_READ_AUDIT" => "1" }, RbConfig.ruby, "-I", lib, "-e", script)

      expect([status.success?, output]).to eq([true, "[true, true]"])
    end

    it "answers a view while an audit runs and the table again after it" do
      index = Rigor::Scope::DiscoveryIndex::EMPTY
      seen = nil
      described_class.audit { seen = index.discovered_classes }

      expect(view_class === seen).to be(true) # rubocop:disable Style/CaseEquality
      expect(index.discovered_classes).to be_a(Hash)
    end

    it "gives one view per table and member, so a memo keyed on the table's identity still hits" do
      table = { "A" => 1 }
      described_class.audit do
        view = described_class.view(:discovered_classes, table)

        expect(described_class.view(:discovered_classes, table)).to equal(view)
        expect(described_class.view(:discovered_superclasses, table)).not_to equal(view)
      end
    end

    it "views no member that is read off the analysed file's own parse" do
      index = Rigor::Scope::DiscoveryIndex::EMPTY
      described_class.audit do
        expect(index.declared_types).to be_a(Hash)
        expect(index.local_constant_names).to be_a(Set)
      end
    end

    it "takes the views off a table on its way into a derived index" do
      index = nil
      described_class.audit do
        base = Rigor::Scope::DiscoveryIndex::EMPTY.with(discovered_includes: { "A" => { x: 1 } })
        nested = { "B" => base.discovered_includes["A"] }
        index = base.with(discovered_classes: base.discovered_includes, discovered_extends: nested)
      end

      expect(index.to_h.values_at(:discovered_classes, :discovered_extends))
        .to eq([{ "A" => { x: 1 } }, { "B" => { x: 1 } }])
      expect(index.to_h[:discovered_extends]["B"]).to be_a(Hash)
    end
  end

  describe "the barrier" do
    it "changes no diagnostic and no recorded edge" do
      paths = write("a.rb" => "class Foo\n  def bar = 1\nend\n",
                    "b.rb" => "class Baz < Foo\n  def qux = Foo.new.bar + bar\nend\n" \
                              "Rigor::Testing.dump_type(Baz.new.qux)\nBaz.new.nope\n")
      off = run(paths)
      on, log, = audited(paths)

      expect(on).to eq(off)
      expect(off.first.map { |row| row[3] }).to include("dump_type: 2")
      expect(log.windows.keys).to eq(paths)
    end

    it "files the def slot a call resolves through, covered by the edge to its file" do
      _, log, report = audited(toplevel)

      expect(log.windows["b.rb"].row?(*helper_row)).to be(true)
      expect(log.windows["b.rb"].record.sources.to_a).to eq(["a.rb"])
      expect(coverage_of(report, "b.rb", helper_row)).to eq(:path)
      expect(report.uncovered).to eq([])
      expect(report.unexplained_edges).to eq([])
      expect(report.clean?).to be(true)
    end

    it "files a miss as the same row as a hit: the bucket's presence, in a table of buckets" do
      paths = write("a.rb" => "class Foo\n  def bar = 1\nend\n\nclass Bare\nend\n",
                    "b.rb" => "Foo.new.bar\nBare.new.nope\n")
      _, log, report = audited(paths)
      present = view_class::PRESENT

      expect(log.windows["b.rb"].row?(:discovered_def_nodes, "Foo", present)).to be(true)
      expect(log.windows["b.rb"].row?(:discovered_def_nodes, "Bare", present)).to be(true)
      expect(log.windows["b.rb"].row?(:discovered_def_nodes, "Bare")).to be(false)
      expect(coverage_of(report, "b.rb", [:discovered_def_nodes, "Bare", present])).to eq(:absent_named)
    end

    it "keeps the reader's site with a row, and nothing when sites are off" do
      _, log, = audited(toplevel)
      _, bare, = audited(toplevel, sites: false)

      site = log.windows["b.rb"].rows.dig(*helper_row)
      expect(site).to match(%r{/lib/rigor/scope\.rb:\d+\z})
      expect(bare.windows["b.rb"].rows.dig(*helper_row)).to be(true)
      expect(log.windows["b.rb"].edge_sites.fetch("a.rb")).to match(%r{/lib/rigor/scope\.rb:\d+\z})
    end

    # The mutation the gate asks for: the recorder files nothing positive, as if the `read_site` calls were deleted.
    it "reports a read whose filing is removed" do
      allow(recorder).to receive(:read_site)
      answer, log, report = audited(toplevel)

      expect(answer.first.map { |row| row[3] }).to eq(["dump_type: 1"])
      expect(log.windows["b.rb"].record.sources.to_a).to eq([])
      expect(report.uncovered.map { |row| [row.consumer, row.member, row.key, row.inner] })
        .to include(["b.rb", *helper_row], ["b.rb", :discovered_def_sources, "<toplevel>", :helper])
      expect(report.uncovered.map(&:site)).to all(match(%r{/lib/rigor/scope\.rb:\d+\z}))
      expect(report.clean?).to be(false)
    end

    # Fault injection (I1): a view that loses its filings leaves the recorder's edge with no row to explain it.
    it "reports an edge no row explains when the views file nothing" do
      report = nil
      described_class.with_fault(:*) { _, _, report = audited(toplevel) }

      expect(report.rows).to eq([])
      expect(report.unexplained_edges.map { |edge| [edge.consumer, edge.path, edge.replayed] })
        .to eq([["b.rb", "a.rb", false]])
      expect(report.clean?).to be(false)
    end

    it "keeps one window for a consumer analysed twice, with the rows and records of both" do
      record = Rigor::Analysis::DependencyRecorder::Record
      log = described_class.audit(sites: false) do
        [[:discovered_def_nodes, "a.rb"], [:discovered_superclasses, "z.rb"]].each do |member, source|
          described_class.window("b.rb") do |window|
            described_class.file(member, "Foo", nil)
            window.records << record.new(consumer: "b.rb", sources: Set[source], missing: Set["class:#{source}"],
                                         symbol_sources: {}, ancestry_sources: Set[])
          end
        end
      end
      window = log.windows.fetch("b.rb")

      expect(window.rows.keys).to match_array(%i[discovered_def_nodes discovered_superclasses])
      expect([window.sources, window.missing]).to eq([Set["a.rb", "z.rb"], Set["class:a.rb", "class:z.rb"]])
      expect(window.record.sources).to eq(Set["z.rb"])
    end

    it "holds the rows a file-derived part's builder filed, apart from the window's other rows" do
      paths = write("a.rb" => "class Maker\n  def self.make = 1\nend\n",
                    "b.rb" => "class Box\n  def fill\n    @value = Maker.make\n  end\nend\nBox.new.fill\n")
      _, log, = audited(paths, sites: false)
      window = log.windows.fetch("b.rb")
      built = window.builder_rows.fetch(:class_ivars)

      expect(window.builder_rows.keys).to match_array(Rigor::Scope::DiscoveryIndex::WorldRegistry.builders.keys)
      expect(built).to include([:discovered_singleton_def_nodes, "Maker", :make])
      expect(built).not_to include([:discovered_def_nodes, "Box", :fill])
      expect(window.row?(:discovered_def_nodes, "Box", :fill)).to be(true)
    end

    it "drops only the faulted member's rows" do
      log = nil
      described_class.with_fault(:discovered_def_nodes) { _, log, = audited(toplevel) }

      expect(log.windows["b.rb"].rows.key?(:discovered_def_nodes)).to be(false)
      expect(log.windows["b.rb"].row?(:discovered_def_sources, "<toplevel>", :helper)).to be(true)
    end
  end

  describe "the census" do
    let(:paths) do
      write("a.rb" => "class Foo\n  def bar = baz\n\n  def baz = 1\nend\n", "b.rb" => "Foo.new.bar\n",
            "c.rb" => "Foo.new.bar\n")
    end

    it "lists a whole-table read by its site, with the files that contribute to the member" do
      _, _, report = audited(paths)
      merge = report.scan_sites.find { |(member, method, _), _| member == :discovered_def_nodes && method == :merge }

      expect(merge).not_to be_nil
      expect(Rigor::ReadAudit::Report.build_site?(merge.first[2])).to be(true)
      expect(merge.last.first(3)).to eq([3, 3, 1])
    end

    it "counts the memo misses that read a row, and marks an edge a memo hit replayed" do
      _, log, report = audited(paths)
      misses, reading, = report.memo_misses.fetch("return memo")

      expect(reading).to be_between(1, misses)
      expect(log.windows.fetch("c.rb").replays).not_to be_empty
      expect(report.memo_misses.fetch(Rigor::ReadAudit::CAPTURE_LABEL)[1]).to be_positive
    end

    # The registry files `constant_sources` under a fold part, so the fold has to hold it: a present entry read as
    # absent would be counted as named by the edge that happens to spell its name.
    it "judges a read of the constant writers' files against the fold, as a present entry" do
      files = write("a.rb" => "module Outer\n  class Widget\n    LIMIT = 3\n\n    def size = 1\n  end\nend\n",
                    "b.rb" => "class Gadget < Outer::Widget\n  def run = size + Outer::Widget::LIMIT\nend\n",
                    "c.rb" => "class User\n  def go = Gadget.new.run + Outer::Widget::LIMIT\nend\n")
      _, _, report = audited(files)
      rows = report.rows.select { |row| row.member == :constant_sources && row.key == "Outer::Widget::LIMIT" }

      expect(rows.map(&:consumer).uniq).to include("b.rb", "c.rb")
      expect(rows.map(&:coverage).uniq).to eq([:path])
    end

    it "files a read of a member no view covers as a whole-table read at its reader's site" do
      _, log, = audited(paths)
      handoffs = log.windows["b.rb"].scans.keys.select { |_, method, _| method == :raw_handoff }
      delegator = Rigor::Scope.instance_method(:discovered_global_write_census).source_location.join(":")

      expect(handoffs.map(&:first).uniq).to eq([:discovered_global_write_census])
      expect(handoffs.map(&:last)).to include(match(%r{/lib/rigor/inference/scope_indexer/program_globals\.rb:\d+\z}))
      expect(handoffs.map(&:last)).not_to include(delegator)
      expect(Rigor::Scope::DiscoveryIndex::WorldRegistry::RAW_HANDOFFS.keys).to eq([:discovered_global_write_census])
    end
  end
end
