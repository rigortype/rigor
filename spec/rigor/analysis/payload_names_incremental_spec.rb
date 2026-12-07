# frozen_string_literal: true

require "spec_helper"
require "tmpdir"

# Issue #3795, review round 2 of #3809 — a `rigor:v1:` payload's class name resolves against the project's source
# classes as well as RBS, so its answer depends on which candidate classes exist. Each candidate the lookup asks the
# source about files its `class:` name edge (ADR-46), held or absent, so a warm `IncrementalSession` re-checks the
# reader when a candidate class appears or disappears in another file and agrees with a full `--no-cache` run.
RSpec.describe "a `rigor:v1:` payload's class name — incremental" do
  def configuration(dir)
    Rigor::Configuration.new("paths" => [File.join(dir, "app")], "signature_paths" => [File.join(dir, "sig")])
  end

  def session_for(dir)
    Rigor::Analysis::IncrementalSession.new(configuration: configuration(dir), paths: [File.join(dir, "app")])
  end

  def types(diagnostics)
    diagnostics.select { |d| d.rule == "dump.type" }.map { |d| d.message.sub("dump_type: ", "") }
  end

  def full_run(dir)
    runner = Rigor::Analysis::Runner.new(configuration: configuration(dir), cache_store: nil)
    types(guarded_run(runner, [File.join(dir, "app")]).diagnostics)
  end

  # `Inner` inside `module Outer; class Checker` reads `Outer::Checker::Inner`, then `Outer::Inner`, then `::Inner`;
  # only the last is declared in RBS, so a source `Outer::Inner` appearing or vanishing changes the answer.
  def write_project(dir)
    FileUtils.mkdir_p([File.join(dir, "app"), File.join(dir, "sig")])
    File.write(File.join(dir, "sig", "checker.rbs"), <<~RBS)
      class Inner
        def top_only: () -> Integer
      end
      module Outer
        class Checker
          %a{rigor:v1:assert value is Inner}
          def check!: (Object value) -> void
          def fetch: () -> Object
        end
      end
    RBS
    reader = File.join(dir, "app", "reader.rb")
    File.write(reader, "o = Outer::Checker.new.fetch\nOuter::Checker.new.check!(o)\nRigor.dump_type(o)\n")
    reader
  end

  def inner_source = "module Outer\n  class Inner\n    def hi = 1\n  end\nend\n"

  it "re-checks the reader when a nearer candidate class APPEARS, matching a full run" do
    Dir.mktmpdir do |dir|
      reader = write_project(dir)
      session = session_for(dir)
      expect(types(guarded_baseline(session))).to eq(["Inner"])

      File.write(File.join(dir, "app", "inner.rb"), inner_source)
      recheck = guarded_recheck(session)
      expect(recheck.affected).to include(reader)
      expect(types(recheck.diagnostics)).to eq(full_run(dir))
      expect(full_run(dir)).not_to eq(["Inner"])
    end
  end

  it "re-checks the reader when the nearer candidate class is DELETED, matching a full run" do
    Dir.mktmpdir do |dir|
      reader = write_project(dir)
      inner = File.join(dir, "app", "inner.rb")
      File.write(inner, inner_source)
      session = session_for(dir)
      expect(types(guarded_baseline(session))).not_to eq(["Inner"])

      FileUtils.rm(inner)
      recheck = guarded_recheck(session)
      expect(recheck.affected).to include(reader)
      expect(types(recheck.diagnostics)).to eq(["Inner"])
      expect(full_run(dir)).to eq(["Inner"])
    end
  end

  it "does not re-check the reader when a class no candidate names appears" do
    Dir.mktmpdir do |dir|
      reader = write_project(dir)
      session = session_for(dir)
      guarded_baseline(session)

      File.write(File.join(dir, "app", "other.rb"), "module Outer\n  class Unrelated\n  end\nend\n")
      expect(guarded_recheck(session).affected).not_to include(reader)

      # The must-fire half on the same session, so the line above cannot pass on a session that re-checks nothing.
      File.write(File.join(dir, "app", "inner.rb"), inner_source)
      expect(guarded_recheck(session).affected).to include(reader)
    end
  end
end
