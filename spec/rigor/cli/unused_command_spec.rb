# frozen_string_literal: true

require "fileutils"
require "json"
require "stringio"
require "timeout"
require "tmpdir"

require "rigor/cli/unused_command"

# ADR-102 — the report end to end, pinned where the fast template scan must not drift from the
# semantics it replaced: a template mention is a SUBSTRING test over the file's text, so a name
# inside a longer identifier still demotes, and a capital-free file can demote nothing.
RSpec.describe Rigor::CLI::UnusedCommand do
  def run_in(dir, *argv)
    out = StringIO.new
    err = StringIO.new
    status = Dir.chdir(dir) { described_class.new(argv: ["--format=json", *argv], out: out, err: err).run }
    [status, JSON.parse(out.string), err.string]
  end

  def write_project(dir, extra_source: nil)
    FileUtils.mkdir_p(File.join(dir, "lib"))
    File.write(File.join(dir, ".rigor.yml"), "paths:\n  - lib\n")
    File.write(File.join(dir, "lib/loner.rb"), "class Loner\nend\n")
    File.write(File.join(dir, "lib/extra.rb"), extra_source) if extra_source
    backdate(dir)
  end

  # The scan cache refuses to record a file modified within its racy window, so fixtures written
  # milliseconds before the run must be aged or nothing would be cached to serve.
  def backdate(dir)
    aged = Time.now - 10
    Dir.glob(File.join(dir, "**/*")).each { |f| File.utime(aged, aged, f) if File.file?(f) }
  end

  # A path argument is taken as written (#1510): `~drafts` is a directory called `~drafts`, so reading it as a user's
  # home must not raise `ArgumentError: user drafts doesn't exist`.
  it "scans a ~name directory argument without raising" do
    Dir.mktmpdir do |dir|
      write_project(dir)
      FileUtils.mkdir_p(File.join(dir, "~drafts"))
      File.write(File.join(dir, "~drafts", "draft.rb"), "class Drafty\nend\n")
      backdate(dir)

      status, report, = run_in(dir, "~drafts")

      expect(status).to eq(0)
      expect(report).to be_a(Hash)
    end
  end

  # #1946 — `Foo.include(Mix)` in a Rails initializer, outside the analysed paths, still makes `Foo` a runtime
  # receiver of `Mix`'s `const_get` on self.
  it "follows an include an initializer outside the analysed paths writes" do
    Dir.mktmpdir do |dir|
      write_project(dir, extra_source: "module Mix\n  def m = self.class.const_get(:X)\nend\n" \
                                       "class Foo\n  class X; end\nend\nclass Unrelated\n  class Dead; end\nend\n")
      FileUtils.mkdir_p(File.join(dir, "config/initializers"))
      File.write(File.join(dir, "config/initializers/mix.rb"), "Foo.include(Mix)\nFoo.new.m\n")
      backdate(dir)

      _, report, = run_in(dir)

      expect(report["candidates"].map { |row| row["name"] }).to eq(%w[Loner Unrelated Unrelated::Dead])
    end
  end

  # #1751 — the command scans absolute paths, so a role rule must be judged against the project root.
  describe "file roles" do
    def write_e2e_project(dir)
      FileUtils.mkdir_p(File.join(dir, "lib"))
      FileUtils.mkdir_p(File.join(dir, "qa"))
      FileUtils.mkdir_p(File.join(dir, "spec"))
      File.write(File.join(dir, ".rigor.yml"), "paths:\n  - lib\n")
      File.write(File.join(dir, "lib/e2e_only.rb"), "class E2eOnly\nend\n")
      File.write(File.join(dir, "lib/spec_only.rb"), "class SpecOnly\nend\n")
      File.write(File.join(dir, "lib/prod.rb"), "class Prod\nend\n")
      File.write(File.join(dir, "lib/main.rb"), "class Main\n  Prod.new\nend\n")
      File.write(File.join(dir, "qa/page.rb"), "class Page\n  E2eOnly.new\nend\n")
      File.write(File.join(dir, "spec/x_spec.rb"), "class XSpec\n  SpecOnly.new\nend\n")
      backdate(dir)
    end

    it "reads a qa/ class-body reference as test evidence" do
      Dir.mktmpdir do |dir|
        write_e2e_project(dir)

        _, report, = run_in(dir, "--entry-point=lib/main.rb")

        expect(report["test_only"].map { |r| r["name"] }).to contain_exactly("E2eOnly", "SpecOnly")
      end
    end

    it "does not read a project checked out under a test/ directory as test code" do
      Dir.mktmpdir do |outer|
        dir = File.join(outer, "test", "proj")
        FileUtils.mkdir_p(dir)
        write_e2e_project(dir)

        _, report, = run_in(dir, "--entry-point=lib/main.rb")

        expect(report["roots"]).to be_positive
        expect(report["test_only"].map { |r| r["name"] }).to contain_exactly("E2eOnly", "SpecOnly")
      end
    end
  end

  # #1760 — one project root for the whole command: the loaded config's directory, realpath'd.
  describe "the project root" do
    def write_helper_project(dir)
      FileUtils.mkdir_p(File.join(dir, "lib"))
      FileUtils.mkdir_p(File.join(dir, "test/support"))
      File.write(File.join(dir, ".rigor.yml"), "paths:\n  - lib\n")
      File.write(File.join(dir, "lib/helped.rb"), "class Helped\nend\n")
      File.write(File.join(dir, "lib/loner.rb"), "class Loner\nend\n")
      File.write(File.join(dir, "test/support/helper.rb"), "Helped.new\n")
      backdate(dir)
    end

    def rows(report)
      report.slice("declared", "candidates", "test_only").transform_values do |value|
        value.is_a?(Array) ? value.map { |row| row["name"] } : value
      end
    end

    it "reads a test helper as test code when run from a subdirectory" do
      Dir.mktmpdir do |dir|
        write_helper_project(dir)

        _, report, = run_in(File.join(dir, "test"), "--config=../.rigor.yml")

        expect(rows(report)).to eq("declared" => 2, "candidates" => ["Loner"], "test_only" => ["Helped"])
      end
    end

    it "reads the config's project when --config points at another directory" do
      Dir.mktmpdir do |dir|
        project = File.join(dir, "proj")
        write_helper_project(project)
        elsewhere = File.join(dir, "elsewhere")
        FileUtils.mkdir_p(elsewhere)

        _, at_root, = run_in(project)
        _, from_elsewhere, = run_in(elsewhere, "--config=#{project}/.rigor.yml")

        expect(rows(from_elsewhere)).to eq(rows(at_root))
        expect(rows(at_root)["test_only"]).to eq(["Helped"])
      end
    end

    it "reads the whole project when the config is kept in a subdirectory" do
      Dir.mktmpdir do |dir|
        FileUtils.mkdir_p(%w[ci lib app spec].map { |sub| File.join(dir, sub) })
        File.write(File.join(dir, "ci/rigor.yml"), "paths:\n  - ../lib\n")
        File.write(File.join(dir, "lib/used.rb"), "class Used\nend\n")
        File.write(File.join(dir, "lib/dead.rb"), "class Dead\nend\n")
        File.write(File.join(dir, "app/main.rb"), "Used.new\n")
        File.write(File.join(dir, "spec/dead_spec.rb"), "Dead.new\n")
        backdate(dir)

        _, report, = run_in(dir, "--config=ci/rigor.yml", "--entry-point=lib/used.rb")

        expect(rows(report)).to eq("declared" => 2, "candidates" => [], "test_only" => ["Dead"])
        expect(report["roots"]).to eq(1)
      end
    end

    # Round 2 of #1888: a root taken as the common ancestor of the config and the analysed paths rose above
    # the project (a sibling path) or sank below the working directory (a monorepo package's config).
    def write_file(dir, rel, source)
      FileUtils.mkdir_p(File.dirname(File.join(dir, rel)))
      File.write(File.join(dir, rel), source)
    end

    it "keeps features/ test code when an analysed path lies outside the project" do
      Dir.mktmpdir do |dir|
        proj = File.join(dir, "proj")
        write_file(proj, ".rigor.yml", "paths:\n  - lib\n  - ../shared\n")
        write_file(proj, "lib/foo.rb", "class Foo\nend\n")
        write_file(proj, "features/step.rb", "Foo.new\n")
        write_file(dir, "shared/util.rb", "class Util\nend\n")
        backdate(dir)

        _, report, = run_in(proj)

        expect(report["test_only"].map { |row| row["name"] }).to eq(["Foo"])
      end
    end

    it "does not read a project under a test/ directory as test code when a path lies outside it" do
      Dir.mktmpdir do |dir|
        proj = File.join(dir, "test/proj")
        write_file(proj, ".rigor.yml", "paths:\n  - lib\n  - ../../other/lib\n")
        write_file(proj, "lib/bar.rb", "class Bar\nend\n")
        write_file(proj, "lib/main.rb", "Bar.new\n")
        write_file(dir, "other/lib/o.rb", "class Other\nend\nOther.new\n")
        backdate(dir)

        _, report, = run_in(proj)

        expect(report["test_only"]).to be_empty
        expect(report["candidates"].map { |row| row["name"] }).not_to include("Bar")
      end
    end

    it "keeps the working directory's references for a package config run from the monorepo root" do
      Dir.mktmpdir do |dir|
        write_file(dir, "pkgs/a/.rigor.yml", "paths:\n  - lib\n")
        write_file(dir, "pkgs/a/lib/a.rb", "class Alib\nend\n")
        write_file(dir, "pkgs/b/lib/b.rb", "Alib.new\n")
        backdate(dir)

        _, report, = run_in(dir, "--config=pkgs/a/.rigor.yml")

        expect(report["candidates"]).to be_empty
      end
    end

    # Round 3 of #1888: a cwd-relative entry point, and the role of a file read only from the working directory.
    it "matches an entry point relative to the working directory in a subdirectory run" do
      Dir.mktmpdir do |dir|
        write_file(dir, ".rigor.yml", "paths:\n  - pkg/lib\n")
        write_file(dir, "pkg/lib/entry.rb", "class Entry\n  def go = Worker.new\nend\n")
        write_file(dir, "pkg/lib/worker.rb", "class Worker\nend\n")
        write_file(dir, "pkg/lib/lonely.rb", "class Lonely\nend\n")
        backdate(dir)

        _, report, = run_in(File.join(dir, "pkg"), "--config=../.rigor.yml", "--entry-point=lib/entry.rb")

        expect(report["candidates"].map { |row| row["name"] }).to eq(["Lonely"])
      end
    end

    it "reads a working-directory file outside the root by its path below the working directory" do
      Dir.mktmpdir do |dir|
        write_file(dir, "proj/.rigor.yml", "paths:\n  - lib\n")
        write_file(dir, "proj/lib/a.rb", "class A\nend\n")
        write_file(dir, "spec/tool/use.rb", "A.new\n")
        backdate(dir)

        _, report, = run_in(File.join(dir, "spec/tool"), "--config=#{dir}/proj/.rigor.yml")

        expect(rows(report)).to eq("declared" => 1, "candidates" => [], "test_only" => [])
      end
    end

    # Round 4 of #1888: a spelling the working directory alone used to give must still count.
    it "matches an entry point written through a symlinked declaration path" do
      Dir.mktmpdir do |dir|
        write_file(dir, "ext/eng/lib/eng_entry.rb", "class EngEntry\nend\n")
        write_file(dir, "proj/.rigor.yml", "paths:\n  - lib\n  - engines/eng/lib\n")
        write_file(dir, "proj/lib/a.rb", "A = 1\nA\n")
        FileUtils.mkdir_p(File.join(dir, "proj/engines"))
        File.symlink(File.join(dir, "ext/eng"), File.join(dir, "proj/engines/eng"))
        backdate(dir)

        _, report, = run_in(File.join(dir, "proj"), "--entry-point=engines/eng/lib/eng_entry.rb")

        expect(report["candidates"].map { |row| row["name"] }).not_to include("EngEntry")
      end
    end

    it "keeps a test helper symlinked from outside the project test code" do
      Dir.mktmpdir do |dir|
        write_file(dir, "proj/.rigor.yml", "paths:\n  - lib\n")
        write_file(dir, "proj/lib/test_thing.rb", "class TestThing\nend\n")
        write_file(dir, "shared/helper_common.rb", "TestThing.new\n")
        FileUtils.mkdir_p(File.join(dir, "proj/test"))
        File.symlink(File.join(dir, "shared/helper_common.rb"), File.join(dir, "proj/test/helper_common.rb"))
        backdate(dir)

        _, report, = run_in(File.join(dir, "proj"))

        expect(report["test_only"].map { |row| row["name"] }).to eq(["TestThing"])
      end
    end

    it "keeps a package's features/ test code when run from the package against an ancestor config" do
      Dir.mktmpdir do |dir|
        write_file(dir, "mono/.rigor.yml", "paths:\n  - packages/a/lib\n")
        write_file(dir, "mono/packages/a/lib/feature_helper.rb", "class FeatureHelper\nend\n")
        write_file(dir, "mono/packages/a/features/steps.rb", "FeatureHelper.new\n")
        backdate(dir)

        _, report, = run_in(File.join(dir, "mono/packages/a"), "--config=../../.rigor.yml")

        expect(report["test_only"].map { |row| row["name"] }).to eq(["FeatureHelper"])
      end
    end

    # Round 5 of #1888: a realpath through a `test/` directory must not make production code test code.
    it "reads production files as production when the project's realpath runs through a test/ directory" do
      Dir.mktmpdir do |dir|
        proj = File.join(dir, "work/test/proj")
        write_file(proj, ".rigor.yml", "paths:\n  - lib\n")
        write_file(proj, "lib/main.rb", "Widget.new\n")
        write_file(proj, "lib/widget.rb", "class Widget\nend\n")
        File.symlink(proj, File.join(dir, "proj"))
        backdate(dir)

        _, report, = run_in(dir, "--config=proj/.rigor.yml")

        expect(report["test_only"]).to be_empty
        expect(report["candidates"]).to be_empty
      end
    end

    it "reads a lib/ file symlinked into the test tree as production" do
      Dir.mktmpdir do |dir|
        write_file(dir, ".rigor.yml", "paths:\n  - lib\n")
        write_file(dir, "lib/main.rb", "Foo.new\n")
        write_file(dir, "test/support/foo.rb", "class Foo\n  def x = Bar.new\nend\n")
        write_file(dir, "lib/bar.rb", "class Bar\nend\n")
        File.symlink(File.join(dir, "test/support/foo.rb"), File.join(dir, "lib/foo.rb"))
        backdate(dir)

        _, report, = run_in(dir)

        expect(report["test_only"]).to be_empty
      end
    end

    # Round 6 of #1888: two reference-only spellings of one file keep both roles.
    it "keeps a production reference when a test-tree symlink points at its file" do
      Dir.mktmpdir do |dir|
        write_file(dir, ".rigor.yml", "paths:\n  - lib\n")
        write_file(dir, "lib/widget.rb", "class Widget\nend\n")
        write_file(dir, "db/seeds.rb", "Widget.new\n")
        FileUtils.mkdir_p(File.join(dir, "spec/support"))
        File.symlink(File.join(dir, "db/seeds.rb"), File.join(dir, "spec/support/seeds.rb"))
        backdate(dir)

        _, report, = run_in(dir)

        expect(rows(report)).to eq("declared" => 1, "candidates" => [], "test_only" => [])
      end
    end

    # Round 7 of #1888: an analysed test spelling of a file must not hide its production spelling's references.
    it "keeps a production reference when a spec/ symlink to the same file is analysed" do
      Dir.mktmpdir do |dir|
        write_file(dir, ".rigor.yml", "paths:\n  - lib\n  - spec/support\n")
        write_file(dir, "lib/helper.rb", "Bar.new\n")
        write_file(dir, "lib/bar.rb", "class Bar\nend\n")
        FileUtils.mkdir_p(File.join(dir, "spec/support"))
        File.symlink(File.join(dir, "lib/helper.rb"), File.join(dir, "spec/support/helper.rb"))
        backdate(dir)

        _, report, = run_in(dir)
        _, by_argv, = run_in(dir, "spec/support/helper.rb", "lib/bar.rb")

        expect(report["test_only"]).to be_empty
        expect(by_argv["test_only"]).to be_empty
      end
    end

    it "keeps production references when lib/ is analysed through a spec/ directory symlink" do
      Dir.mktmpdir do |dir|
        write_file(dir, ".rigor.yml", "paths:\n  - lib\n")
        write_file(dir, "lib/main.rb", "Widget.new\n")
        write_file(dir, "lib/widget.rb", "class Widget\nend\n")
        FileUtils.mkdir_p(File.join(dir, "spec"))
        File.symlink(File.join(dir, "lib"), File.join(dir, "spec/support"))
        backdate(dir)

        _, report, = run_in(dir, "spec/support")

        expect(rows(report)).to eq("declared" => 1, "candidates" => [], "test_only" => [])
      end
    end

    # Round 8 of #1888: an entry point naming the analysed spelling the report does not print.
    it "matches an entry point against every analysed spelling of a file" do
      Dir.mktmpdir do |dir|
        write_file(dir, ".rigor.yml", "paths:\n  - lib\n  - tools\n")
        write_file(dir, "lib/entry.rb", "class Entry\n  def x = Used\nend\n")
        write_file(dir, "lib/used.rb", "class Used\nend\n")
        FileUtils.mkdir_p(File.join(dir, "tools"))
        File.symlink(File.join(dir, "lib/entry.rb"), File.join(dir, "tools/entry_cli.rb"))
        backdate(dir)

        _, report, = run_in(dir, "--entry-point=tools/entry_cli.rb")

        expect(report["candidates"]).to be_empty
      end
    end

    it "scans each file once when the project is reached through a symlink" do
      Dir.mktmpdir do |dir|
        project = File.join(dir, "proj")
        write_helper_project(project)
        File.write(File.join(project, "lib/twin.rb"), "class Twin\nend\nTwin.new\n")
        link = File.join(dir, "link")
        File.symlink(project, link)
        backdate(project)

        allow(Rigor::Analysis::Reachability::Scan).to receive(:call).and_call_original
        _, through_link, = run_in(link, "--config=#{link}/.rigor.yml")
        # Four Ruby files, each scanned once — not once under the link's spelling and again under the realpath.
        expect(Rigor::Analysis::Reachability::Scan).to have_received(:call).exactly(4).times
        _, direct, = run_in(project)

        expect(rows(through_link)).to eq(rows(direct))
        expect(through_link["declared"]).to eq(3)
      end
    end
  end

  describe "template mentions (ADR-102 WD4)" do
    it "demotes a declaration named inside a longer identifier — substring, not token, semantics" do
      Dir.mktmpdir do |dir|
        write_project(dir)
        File.write(File.join(dir, "config.yml"), "widget: LonerRegistry\n")

        status, report, = run_in(dir)

        expect(status).to eq(0)
        row = report.fetch("undecidable").find { |u| u.fetch("name") == "Loner" }
        expect(row).not_to be_nil
        expect(row.fetch("reason")).to include("config.yml")
        expect(report.fetch("candidates").map { |c| c.fetch("name") }).not_to include("Loner")
      end
    end

    it "spans a mention split around punctuation the way the raw text reads it" do
      Dir.mktmpdir do |dir|
        write_project(dir, extra_source: "module Ns\n  class Deep\n  end\nend\n")
        File.write(File.join(dir, "config.yml"), %(entry: "Ns::Deep"\n))

        _, report, = run_in(dir)

        expect(report.fetch("undecidable").map { |u| u.fetch("name") }).to include("Ns::Deep")
      end
    end

    it "keeps the candidate when the name never appears, even in capital-free prose that echoes it" do
      Dir.mktmpdir do |dir|
        write_project(dir)
        File.write(File.join(dir, "config.yml"), "note: the loner registry stays lowercase\n")

        _, report, = run_in(dir)

        expect(report.fetch("candidates").map { |c| c.fetch("name") }).to include("Loner")
        expect(report.fetch("undecidable")).to be_empty
      end
    end
  end

  # Issue #882 — ADR-102 WD6's ownership test is "does something OUTSIDE the project already declare this
  # name?", and the environment answering it was built from `libraries:` alone. A gem whose signatures reach
  # the project through an installed `rbs collection` (or the bundle's per-gem `sig/`) was therefore invisible
  # to the test, so reopening one of its classes registered a project declaration nothing references — the
  # exact artifact WD6 exists to suppress, on a report whose adjudicated precision is 7.0%.
  describe "ownership against the project's dependency sources" do
    def install_collection(dir, gem_name, version, rbs)
      gem_dir = File.join(dir, ".gem_rbs_collection", gem_name, version)
      FileUtils.mkdir_p(gem_dir)
      File.write(File.join(gem_dir, "#{gem_name}.rbs"), rbs)
      File.write(File.join(dir, "rbs_collection.lock.yaml"), <<~YAML)
        ---
        path: ".gem_rbs_collection"
        gems:
        - name: #{gem_name}
          version: '#{version}'
          source:
            type: git
            name: ruby/gem_rbs_collection
            remote: https://github.com/ruby/gem_rbs_collection.git
            revision: abc
            repo_dir: gems
        gemfile_lock_path: Gemfile.lock
      YAML
    end

    it "keeps a class the rbs collection declares out of the candidate list" do
      Dir.mktmpdir do |dir|
        FileUtils.mkdir_p(File.join(dir, "lib"))
        File.write(File.join(dir, ".rigor.yml"), <<~YAML)
          paths:
            - lib
          rbs_collection:
            lockfile: rbs_collection.lock.yaml
            auto_detect: false
        YAML
        install_collection(dir, "legacybase", "1.0", "class LegacyBase\nend\n")
        File.write(File.join(dir, "lib/legacy_base.rb"), "class LegacyBase\n  def helper = 1\nend\n")
        # The discrimination control: same shape, same absence of references, declared by nobody but the
        # project. It must still be reported, or the example would pass on an environment that knows
        # everything just as happily as on one that knows the collection.
        File.write(File.join(dir, "lib/loner.rb"), "class Loner\nend\n")
        backdate(dir)

        status, report, = run_in(dir)

        expect(status).to eq(0)
        names = report.fetch("candidates").map { |c| c.fetch("name") }
        expect(names).to include("Loner")
        expect(names).not_to include("LegacyBase")
      end
    end
  end

  # #4068 — references come from the Ruby files the references corpus recognises (ADR-136), not only
  # `**/*.{rb,rake}`: an extensionless script with a Ruby shebang, a `Rakefile` and `config.ru` all load code
  # that names a class. A shell script naming the same word, a binary file and an unreferenced class do not.
  describe "reference files (#4068)" do
    def write_script_project(dir)
      FileUtils.mkdir_p(File.join(dir, "lib"))
      FileUtils.mkdir_p(File.join(dir, "exe"))
      FileUtils.mkdir_p(File.join(dir, "bin"))
      File.write(File.join(dir, ".rigor.yml"), "paths:\n  - lib\n")
      File.write(File.join(dir, "lib/cli.rb"), "class Cli\n  def self.start = puts(\"start\")\nend\n")
      File.write(File.join(dir, "lib/builder.rb"), "class Builder\n  def build = puts(\"build\")\nend\n")
      File.write(File.join(dir, "lib/web.rb"), "class Web\nend\n")
      File.write(File.join(dir, "lib/shadow.rb"), "class Shadow\n  def self.start = puts(\"start\")\nend\n")
      File.write(File.join(dir, "lib/orphan.rb"), "class Orphan\nend\n")
      File.write(File.join(dir, "exe/tool"), "#!/usr/bin/env ruby\nrequire_relative \"../lib/cli\"\nCli.start\n")
      File.write(File.join(dir, "Rakefile"), "require_relative \"lib/builder\"\ntask(:default) { Builder.new.build }\n")
      File.write(File.join(dir, "config.ru"), "require_relative \"lib/web\"\nrun Web\n")
      File.write(File.join(dir, "bin/shadow"), "#!/bin/sh\nShadow.start\n")
      File.write(File.join(dir, "bin/blob"), "\x00\xff\xfe\x00Orphan\x00".b)
      backdate(dir)
    end

    it "reads a Ruby shebang script, a Rakefile and config.ru as references, and leaves a shell script out" do
      Dir.mktmpdir do |dir|
        write_script_project(dir)

        status, report, err = run_in(dir)

        expect(status).to eq(0)
        expect(err).to be_empty
        expect(report.fetch("declared")).to eq(5)
        expect(report.fetch("candidates").map { |row| row.fetch("name") }).to contain_exactly("Orphan", "Shadow")
        expect(report.fetch("test_only")).to be_empty
        expect(report.fetch("reachable")).to eq(3)
      end
    end

    # A FIFO is not a regular file, and opening one blocks until a writer appears: the run must skip it and finish.
    it "skips a FIFO without opening it, so the run finishes and its candidates are unchanged" do
      Dir.mktmpdir do |dir|
        write_script_project(dir)
        File.mkfifo(File.join(dir, "exe/fifo"))

        status, report, = Timeout.timeout(30) { run_in(dir) }

        expect(status).to eq(0)
        expect(report.fetch("candidates").map { |row| row.fetch("name") }).to contain_exactly("Orphan", "Shadow")
      end
    end

    # The read fails with EACCES; the class it names is therefore not referenced and stays a candidate. Root reads
    # a mode-000 file regardless, so the example cannot run as root.
    it "leaves a class named only by an unreadable Ruby-shebang file a candidate" do
      skip "root reads a mode-000 file" if Process.uid.zero?

      Dir.mktmpdir do |dir|
        write_script_project(dir)
        File.write(File.join(dir, "lib/locked.rb"), "class Locked\nend\n")
        locked = File.join(dir, "bin/locked")
        File.write(locked, "#!/usr/bin/env ruby\nLocked.go\n")
        File.chmod(0o000, locked)

        status, report, = run_in(dir)

        expect(status).to eq(0)
        names = report.fetch("candidates").map { |row| row.fetch("name") }
        expect(names).to contain_exactly("Locked", "Orphan", "Shadow")
      end
    end

    # The shebang's `ruby` sits at the read bound: a head cut there would match `ruby` through `\z`, but the full
    # first line reads `ruby-foo`, which is not Ruby. The class it names stays a candidate.
    it "does not read a shebang from a first line the read bound cuts short" do
      Dir.mktmpdir do |dir|
        write_script_project(dir)
        File.write(File.join(dir, "lib/cut.rb"), "class Cut\nend\n")
        File.write(File.join(dir, "bin/cut"), "#!/usr/bin/#{'x' * 497}ruby-foo\nCut.go\n")
        backdate(dir)

        _, report, = run_in(dir)

        expect(report.fetch("candidates").map { |row| row.fetch("name") }).to include("Cut")
      end
    end

    # Configured `exclude:` patterns apply before a file is opened: an excluded extensionless Ruby script is never
    # read, so the class it names stays a candidate.
    it "never opens a file under a configured exclude pattern" do
      Dir.mktmpdir do |dir|
        write_script_project(dir)
        File.write(File.join(dir, ".rigor.yml"), "paths:\n  - lib\nexclude:\n  - \"excluded/**\"\n")
        FileUtils.mkdir_p(File.join(dir, "excluded"))
        File.write(File.join(dir, "lib/gone.rb"), "class Gone\nend\n")
        File.write(File.join(dir, "excluded/script"), "#!/usr/bin/env ruby\nGone.go\n")
        backdate(dir)
        allow(File).to receive(:open).and_call_original

        status, report, = run_in(dir)

        expect(status).to eq(0)
        expect(File).not_to have_received(:open).with(a_string_including("/excluded/"), any_args)
        expect(report.fetch("candidates").map { |row| row.fetch("name") }).to include("Gone")
      end
    end
  end

  describe "the per-file scan cache" do
    it "serves the second run without re-scanning an unchanged file, with an identical report" do
      Dir.mktmpdir do |dir|
        write_project(dir)
        File.write(File.join(dir, "config.yml"), "widget: LonerRegistry\n")
        backdate(dir)
        scans = 0
        allow(Rigor::Analysis::Reachability::Scan).to receive(:call).and_wrap_original do |original, **kwargs|
          scans += 1
          original.call(**kwargs)
        end

        _, first, = run_in(dir)
        after_first = scans
        _, second, = run_in(dir)

        expect(second).to eq(first)
        expect(after_first).to be_positive
        expect(scans).to eq(after_first)
        expect(File.exist?(File.join(dir, ".rigor/cache/reachability-scan.bundle"))).to be(true)
      end
    end

    it "re-scans an edited file and the report reflects the edit" do
      Dir.mktmpdir do |dir|
        write_project(dir)
        run_in(dir)

        File.write(File.join(dir, "lib/loner.rb"), "class Loner\nend\nclass Newcomer\nend\n")
        _, report, = run_in(dir)

        expect(report.fetch("candidates").map { |c| c.fetch("name") }).to include("Loner", "Newcomer")
      end
    end

    it "recovers from a corrupt bundle by recomputing everything" do
      Dir.mktmpdir do |dir|
        write_project(dir)
        _, first, = run_in(dir)

        File.write(File.join(dir, ".rigor/cache/reachability-scan.bundle"), "not a bundle")
        _, second, = run_in(dir)

        expect(second).to eq(first)
      end
    end
  end

  # ADR-102 WD5 — the refusal is the soundness boundary made visible, and the ADR requires a spec to
  # pin it: the failure mode of silently absorbing `--incremental` is a confidently-wrong candidate
  # list, which no later run reports as an error.
  describe "`--incremental` (ADR-102 WD5)" do
    def run_raw(dir, *argv)
      out = StringIO.new
      err = StringIO.new
      status = Dir.chdir(dir) { described_class.new(argv: argv, out: out, err: err).run }
      [status, out.string, err.string]
    end

    it "refuses `--incremental` with a non-zero exit and an explanatory message" do
      Dir.mktmpdir do |dir|
        write_project(dir)
        status, out, err = run_raw(dir, "--incremental")

        expect(status).to eq(Rigor::CLI::EXIT_USAGE)
        expect(status).not_to eq(0)
        expect(err).to include("does not support --incremental")
        expect(err).to include("whole-project")
        expect(out).to be_empty
      end
    end

    it "refuses it wherever it appears in the argument list" do
      Dir.mktmpdir do |dir|
        write_project(dir)
        status, _out, err = run_raw(dir, "--format=json", "--incremental", "lib")

        expect(status).to eq(Rigor::CLI::EXIT_USAGE)
        expect(err).to include("does not support --incremental")
      end
    end

    # The control: the refusal must be specific to the rejected flag, not a broken option parser.
    it "still runs a whole-project report when the flag is absent" do
      Dir.mktmpdir do |dir|
        write_project(dir)
        status, payload, err = run_in(dir)

        expect(status).to eq(0)
        expect(err).not_to include("--incremental")
        expect(payload).to have_key("candidates")
      end
    end
  end
end
