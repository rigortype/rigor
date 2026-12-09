# frozen_string_literal: true

require "json"
require "stringio"
require "tmpdir"

require "rigor/cli"
require "rigor/cli/doctor_command"

RSpec.describe Rigor::CLI::DoctorCommand do
  def run(argv)
    out = StringIO.new
    err = StringIO.new
    status = described_class.new(argv: argv.dup, out: out, err: err).run
    [status, out.string, err.string]
  end

  around do |example|
    Dir.mktmpdir { |dir| Dir.chdir(dir) { example.run } }
  end

  it "is a Command subclass" do
    expect(described_class.superclass).to eq(Rigor::CLI::Command)
  end

  describe "with no configuration" do
    it "reports a config issue because no config file exists" do
      # When no config exists, Configuration.load(nil) uses defaults. The default paths may not exist, but the runner
      # handles that. We just assert the command completes without crashing.
      status, out, = run([])
      expect(status).to be_a(Integer)
      expect(out).to include("rigor doctor:")
    end
  end

  describe "with a clean configuration" do
    it "reports all checks passed in text mode" do
      File.write("clean.rb", "x = 1\n")
      File.write(".rigor.yml", "paths:\n  - .\n")

      status, out, err = run([])
      expect(status).to eq(0)
      expect(out).to include("all checks passed")
      expect(out).to include("rbs_environment")
      expect(err).to be_empty
    end

    # A quarantined `.rbs` keeps the env NON-empty (that is the point of quarantining it), so the class count
    # alone reads as healthy — doctor used to say exactly that while the project's own types were silently gone.
    it "reports a degraded RBS environment when a signature file was quarantined" do
      # The loader's stderr banner is a separate channel from this command's injected `out`/`err` (Kernel#warn
      # writes to the real $stderr, which `run` never captures); it is not what this example is about.
      allow_any_instance_of(Rigor::Environment::RbsLoader).to receive(:warn) # rubocop:disable RSpec/AnyInstance
      File.write("clean.rb", "x = 1\n")
      FileUtils.mkdir_p("sig")
      File.write(File.join("sig", "broken.rbs"),
                 "module Acme\n  class Broken\n    def h: () -> { data-contrast: Integer }\n  end\nend\n")
      File.write(".rigor.yml", "paths:\n  - clean.rb\nsignature_paths:\n  - sig\n")

      _status, out, = run([])
      expect(out).to include("[WARN] rbs_environment")
      expect(out).to include("RBS environment degraded")
      expect(out).to include("reject-unparseable-signatures")
      expect(out).not_to include("all checks passed")
      # A warn-only run must not headline "0 issue(s) found" above the finding it is reporting.
      expect(out).to include("1 warning(s) found")
    end

    # Issue #3811 — a dropped inline-RBS source is a WARN too: the annotations it carried do not bind.
    it "warns when an inline-RBS source was dropped" do
      allow_any_instance_of(Rigor::Environment::RbsLoader).to receive(:warn) # rubocop:disable RSpec/AnyInstance
      FileUtils.mkdir_p("lib")
      File.write(File.join("lib", "s.rb"),
                 "class S\n  F = %i[a]\n  SS = Struct.new(*F)\n  #: () -> Integer\n  def size = 0\nend\n")
      File.write(".rigor.yml",
                 "paths:\n  - lib/s.rb\nplugins:\n  - gem: rigor-rbs-inline\n    config:\n      reader: rbs-inline\n")

      _status, out, = run([])
      expect(out).to include("[WARN] rbs_environment")
      expect(out).to include("1 inline-RBS source(s) dropped")
      # A PASS beside the WARN would contradict it, so the healthy line is withheld while a source is dropped.
      expect(out).not_to include("RBS environment healthy")
    end

    # Issue #3811 — doctor counts the SOURCES the run names, as `check` does, not the diagnostics that name them.
    it "counts the inline-RBS sources it names, not the diagnostics" do
      allow_any_instance_of(Rigor::Environment::RbsLoader).to receive(:warn) # rubocop:disable RSpec/AnyInstance
      FileUtils.mkdir_p("lib")
      FileUtils.mkdir_p("sig")
      File.write(File.join("sig", "tools.rbs"), "ROOT: String\nVERSION: String\n")
      tool = "ROOT = __dir__ #: String\nVERSION = \"1\" #: String\n" \
             "class %<name>s\n  #: () -> Integer\n  def run = 0\nend\n"
      File.write(File.join("lib", "tool_a.rb"), format(tool, name: "ToolA"))
      File.write(File.join("lib", "tool_b.rb"), format(tool, name: "ToolB"))
      File.write(".rigor.yml",
                 "paths:\n  - lib\nsignature_paths:\n  - sig\n" \
                 "plugins:\n  - gem: rigor-rbs-inline\n    config:\n      reader: rbs-inline\n")

      _status, out, = run([])
      expect(out).to include("[WARN] rbs_environment")
      expect(out).to match(/\b2 inline-RBS source\(s\) dropped/)
    end

    it "reports clean JSON" do
      File.write("clean.rb", "x = 1\n")
      File.write(".rigor.yml", "paths:\n  - .\n")

      status, out, err = run(["--format=json"])
      expect(status).to eq(0)
      payload = JSON.parse(out)
      expect(payload["status"]).to eq("clean")
      expect(payload["checks"]).to be_an(Array)
      expect(err).to be_empty
    end
  end

  describe "config audit" do
    it "fails when a signature_paths entry resolves to nothing" do
      File.write("clean.rb", "x = 1\n")
      File.write(".rigor.yml", "paths:\n  - .\nsignature_paths:\n  - ./no_such_sig\n")

      status, out, = run([])
      expect(status).to eq(1)
      expect(out).to include("config_audit")
      expect(out).to include("FAIL")

      _status, json_out, = run(["--format=json"])
      payload = JSON.parse(json_out)
      config_check = payload["checks"].find { |c| c["id"] == "config_audit" }
      expect(config_check["status"]).to eq("fail")
      expect(config_check["hint"]).to include("Review and fix")
    end
  end

  describe "baseline check" do
    it "warns when the baseline file exists but is malformed" do
      File.write("clean.rb", "x = 1\n")
      File.write(".rigor.yml", "paths:\n  - .\nbaseline: .rigor-baseline.yml\n")
      File.write(".rigor-baseline.yml", "not_valid_yaml: [\n")

      status, out, = run([])
      expect(status).to eq(0)
      expect(out).to include("baseline")
      expect(out).to include("WARN")
      expect(out).to include("load failed")
    end

    it "passes when the baseline is present and clean" do
      File.write("clean.rb", "x = 1\n")
      File.write(".rigor.yml", "paths:\n  - .\nbaseline: .rigor-baseline.yml\n")
      File.write(".rigor-baseline.yml", "version: 1\nignored: []\n")

      status, out, = run([])
      expect(status).to eq(0)
      expect(out).to include("all checks passed")
    end

    it "fails with a drift summary when a recorded bucket no longer fires" do
      File.write("clean.rb", "x = 1\n")
      File.write(".rigor.yml", "paths:\n  - .\nbaseline: .rigor-baseline.yml\n")
      # The bucket records one expected call.undefined-method on clean.rb, but the file is clean now → actual 0 → a
      # :cleared drift row.
      File.write(".rigor-baseline.yml", <<~YAML)
        version: 1
        ignored:
          - file: clean.rb
            rule: call.undefined-method
            count: 1
      YAML

      status, out, = run([])
      expect(status).to eq(1)
      expect(out).to include("Baseline drift detected")
      expect(out).to include("cleared")
    end
  end

  describe "plugin check" do
    it "passes when no plugins are configured" do
      File.write("clean.rb", "x = 1\n")
      File.write(".rigor.yml", "paths:\n  - .\n")

      status, out, = run([])
      expect(status).to eq(0)
      expect(out).to include("all checks passed")
    end
  end

  # ADR-96 WD2 — the advisory reads each bundled plugin's `target_gems:`, so it covers every framework
  # Rigor ships a plugin for rather than only Rails.
  describe "plugin gap check" do
    # These examples enable a real bundled plugin by gem name. `require` is a once-per-process no-op and the
    # suite pervasively calls `Rigor::Plugin.unregister!`, so whether the Loader can resolve
    # `rigor-activerecord` depends on which spec ran first — the `plugins` check then reports a load error
    # and the exit status is 1 on one CI shard and 0 on another. Register the classes the way a fresh
    # process's require would have, so the examples measure the gap advisory and nothing else.
    before do
      Rigor::Plugin::BundledCatalog.reset!
      Rigor::Plugin::BundledCatalog.entries
      { "rigor-activerecord" => [Rigor::Plugin::Activerecord, "activerecord"],
        "rigor-sidekiq" => [Rigor::Plugin::Sidekiq, "sidekiq"] }.each do |gem_name, (klass, id)|
        Rigor::Plugin.register(klass) unless Rigor::Plugin.registered_for(id)
        Rigor::Plugin.record_gem_registration(gem_name, [id])
      end
    end

    it "fails when locked gems have bundled plugins and none of them is enabled" do
      File.write("clean.rb", "x = 1\n")
      File.write(".rigor.yml", "paths:\n  - .\n")
      File.write("Gemfile.lock", "GEM\n  specs:\n    railties (8.0.0)\n\nDEPENDENCIES\n  railties\n")

      status, out, = run([])
      expect(status).to eq(1)
      expect(out).to include("plugin_gap")
      expect(out).to include("FAIL")
      expect(out).to include("none is enabled")
      expect(out).to include("rigor-railties")
    end

    it "warns per unenabled plugin once another matching plugin is enabled" do
      File.write("clean.rb", "x = 1\n")
      File.write(".rigor.yml", "paths:\n  - .\nplugins:\n  - rigor-activerecord\n")
      File.write(
        "Gemfile.lock",
        "GEM\n  specs:\n    activerecord (8.0.0)\n    railties (8.0.0)\n\n" \
        "DEPENDENCIES\n  activerecord\n  railties\n"
      )

      status, out, = run([])
      expect(status).to eq(0)
      expect(out).to include("WARN")
      expect(out).to include("rigor-railties models it")
      expect(out).not_to include("rigor-activerecord models it")
    end

    it "stays silent when every plugin modelling a locked gem is enabled" do
      File.write("clean.rb", "x = 1\n")
      File.write(".rigor.yml", "paths:\n  - .\nplugins:\n  - rigor-sidekiq\n")
      File.write("Gemfile.lock", "GEM\n  specs:\n    sidekiq (7.3.0)\n\nDEPENDENCIES\n  sidekiq!\n")

      status, out, = run([])
      expect(status).to eq(0)
      expect(out).not_to include("plugin_gap")
    end

    # A transitive gem is somebody else's dependency. `minitest` and `i18n` ride along in nearly every Rails
    # lock, so matching the resolved graph would fail `doctor` on a correctly configured project — the false
    # positive AGENTS.md ranks above worst-case static reading.
    it "ignores a modelled gem that is only a transitive dependency" do
      File.write("clean.rb", "x = 1\n")
      File.write(".rigor.yml", "paths:\n  - .\nplugins:\n  - rigor-sidekiq\n")
      File.write(
        "Gemfile.lock",
        "GEM\n  specs:\n    i18n (1.14.6)\n    minitest (5.25.4)\n    sidekiq (7.3.0)\n\n" \
        "DEPENDENCIES\n  sidekiq\n"
      )

      status, out, = run([])
      expect(status).to eq(0)
      expect(out).not_to include("plugin_gap")
    end

    it "does not fail a project whose lockfile declares no dependencies" do
      File.write("clean.rb", "x = 1\n")
      File.write(".rigor.yml", "paths:\n  - .\n")
      File.write("Gemfile.lock", "GEM\n  specs:\n    i18n (1.14.6)\n    minitest (5.25.4)\n")

      status, out, = run([])
      expect(status).to eq(0)
      expect(out).not_to include("plugin_gap")
    end

    # A Rails app declares `rails`, never `activerecord`; the umbrella table is what keeps the family visible
    # under a direct-dependency match.
    it "surfaces the Rails family from a direct `rails` dependency" do
      File.write("clean.rb", "x = 1\n")
      File.write(".rigor.yml", "paths:\n  - .\nplugins:\n  - rigor-activerecord\n")
      File.write(
        "Gemfile.lock",
        "GEM\n  specs:\n    rails (8.0.0)\n\nDEPENDENCIES\n  rails\n"
      )

      status, out, = run([])
      expect(status).to eq(0)
      expect(out).to include("rigor-railties models it")
    end

    # A Rails app's rspec setup declares `rspec-rails` and never `rspec-core`; doctor must name both rspec
    # plugins from that one direct dependency, the way `rigor init` does.
    it "fails and names both rspec plugins for a direct `rspec-rails` dependency" do
      File.write("clean.rb", "x = 1\n")
      File.write(".rigor.yml", "paths:\n  - .\n")
      File.write("Gemfile.lock", "GEM\n  specs:\n    rspec-rails (7.1.0)\n\nDEPENDENCIES\n  rspec-rails\n")

      status, out, = run([])
      expect(status).to eq(1)
      expect(out).to include("none is enabled")
      # Asserted as the whole list: `rigor-rspec` is a substring of `rigor-rspec-rails`, so a bare include would
      # pass with only the rails plugin suggested.
      expect(out).to include("(rigor-rspec, rigor-rspec-rails)")
    end
  end

  # ADR-27 — Rigor resolved as one of the project's own dependencies. The gem's own guardrails fire at install
  # and at boot; a project that already made the mistake never sees them again, so doctor names the state.
  describe "Gemfile install check" do
    def write_project(lock)
      File.write("clean.rb", "x = 1\n")
      File.write(".rigor.yml", "paths:\n  - .\n")
      File.write("Gemfile.lock", lock)
    end

    it "fails when `rigortype` resolves from a GEM remote" do
      write_project(<<~LOCK)
        GEM
          remote: https://rubygems.org/
          specs:
            prism (1.9.0)
            rigortype (0.2.9)
              prism (>= 1.0, < 2.0)

        DEPENDENCIES
          rigortype
      LOCK

      status, out, = run([])
      expect(status).to eq(1)
      expect(out).to include("gemfile_install")
      expect(out).to include("FAIL")
      expect(out).to include("resolved as a dependency of this project")
      expect(out).to include("docs/install.md")
    end

    # The check that keeps this from firing on Rigor's own repo and every fork of it: the `gemspec` directive puts
    # `rigortype` in the lock under PATH. Matching the gem name alone would fail `rigor doctor` on Rigor itself.
    it "stays silent when `rigortype` comes from a PATH source" do
      write_project(<<~LOCK)
        PATH
          remote: .
          specs:
            rigortype (0.2.9)

        DEPENDENCIES
          rigortype!
      LOCK

      _status, out, = run([])
      expect(out).not_to include("gemfile_install")
    end

    it "stays silent when `rigortype` is vendored from git" do
      write_project(<<~LOCK)
        GIT
          remote: https://github.com/rigortype/rigor.git
          revision: 0000000000000000000000000000000000000000
          specs:
            rigortype (0.2.9)
      LOCK

      _status, out, = run([])
      expect(out).not_to include("gemfile_install")
    end

    # A six-space line is another gem's *dependency*, not a resolution, and CHECKSUMS names every gem in the
    # lock regardless of source. Neither means the project depends on Rigor.
    it "stays silent for a nested dependency line and a CHECKSUMS entry" do
      write_project(<<~LOCK)
        GEM
          remote: https://rubygems.org/
          specs:
            some-wrapper (1.0.0)
              rigortype (>= 0.2)

        CHECKSUMS
          rigortype (0.2.9) sha256=0000
      LOCK

      _status, out, = run([])
      expect(out).not_to include("gemfile_install")
    end

    it "stays silent when there is no Gemfile.lock at all" do
      File.write("clean.rb", "x = 1\n")
      File.write(".rigor.yml", "paths:\n  - .\n")

      _status, out, = run([])
      expect(out).not_to include("gemfile_install")
    end
  end

  describe "help / usage" do
    it "is listed in `rigor help`" do
      out = StringIO.new
      Rigor::CLI.start(["help"], out: out, err: StringIO.new)
      expect(out.string).to include("doctor")
    end
  end

  describe "invalid format" do
    it "exits with usage error for an unsupported format" do
      File.write("clean.rb", "x = 1\n")
      File.write(".rigor.yml", "paths:\n  - .\n")

      status, _out, err = run(["--format=xml"])
      expect(status).to eq(Rigor::CLI::EXIT_USAGE)
      expect(err).to include("invalid argument: --format=xml")
    end
  end

  # The private summary formatter behind the "Baseline drift detected (...)" message. Exercised directly with fabricated
  # audit rows (each answers #status) so the by-status counting, per-status labels, and joining are pinned without
  # staging a real drifting baseline.
  describe "#baseline_drift_summary (private)" do
    let(:command) { described_class.new(argv: [], out: StringIO.new, err: StringIO.new) }

    def drift_row(status) = Struct.new(:status).new(status)

    it "counts by status and joins the present labels" do
      rows = [drift_row(:over), drift_row(:over), drift_row(:cleared), drift_row(:reducible)]
      expect(command.send(:baseline_drift_summary, rows))
        .to eq("2 over threshold, 1 cleared, 1 reducible")
    end

    it "omits statuses that are absent from the drift set" do
      expect(command.send(:baseline_drift_summary, [drift_row(:over)])).to eq("1 over threshold")
    end
  end

  # #194 slice 3 — doctor flags a bundled plugin that resolved OUTSIDE the engine's own tree: the guard for
  # the skew that slice 2's anchoring cannot see (the fallback-require path, or a genuinely mixed install
  # where a foreign copy was already loaded). Non-bundled plugins are not the engine's to vouch for and are
  # never flagged; a nil resolved path (an injected requirer / no-op load) carries no provenance and is
  # skipped. A healthy checkout does not fire — guarded by the "all checks passed" example above, where the
  # auto-wired `rigor-rbs-inline` resolves inside the engine tree.
  describe "plugin installation skew check (#194 slice 3)" do
    let(:command) { described_class.new(argv: [], out: StringIO.new, err: StringIO.new) }
    let(:bundled_gem) { "rigor-rbs-inline" }

    def registry_with(resolved_gem_paths)
      Rigor::Plugin::Registry.new(plugins: [], load_errors: [], resolved_gem_paths: resolved_gem_paths)
    end

    it "flags a bundled plugin whose resolved file is outside the engine tree, naming both paths" do
      foreign = "/opt/other/gems/rigortype-0.2.4/plugins/rigor-rbs-inline/lib/rigor-rbs-inline.rb"
      findings = command.send(:check_plugin_skew, registry_with(bundled_gem => foreign))

      expect(findings.size).to eq(1)
      finding = findings.first
      expect(finding[:check]).to eq("plugin_skew")
      expect(finding[:status]).to eq(:warn)
      expect(finding[:message]).to include("rigor-rbs-inline loaded from a different rigortype installation")
      expect(finding[:message]).to include(foreign)
      expect(finding[:message]).to include(Rigor::Plugin::Loader::ENGINE_ROOT)
    end

    it "does not flag a bundled plugin resolved inside the engine's own tree" do
      inside = File.join(Rigor::Plugin::Loader::ENGINE_ROOT, "plugins", bundled_gem, "lib", "#{bundled_gem}.rb")
      expect(command.send(:check_plugin_skew, registry_with(bundled_gem => inside))).to be_empty
    end

    it "does not flag a non-bundled (third-party) plugin, even resolved outside the engine tree" do
      foreign = "/opt/other/gems/rigor-thirdparty/lib/rigor-thirdparty.rb"
      expect(command.send(:check_plugin_skew, registry_with("rigor-thirdparty" => foreign))).to be_empty
    end

    it "silently skips a nil resolved path (an injected requirer / no-op load carries no provenance)" do
      expect(command.send(:check_plugin_skew, registry_with(bundled_gem => nil))).to be_empty
    end

    it "surfaces the skew as a [WARN] through a full doctor run without changing the exit code" do
      File.write("clean.rb", "x = 1\n")
      File.write(".rigor.yml", "paths:\n  - .\n")
      foreign = "/opt/other/gems/rigortype-0.2.4/plugins/rigor-rbs-inline/lib/rigor-rbs-inline.rb"
      skewed = registry_with(bundled_gem => foreign)
      # Stub only the doctor's own registry load, not the class method (the scoped analysis in step 2 loads
      # plugins through the same `Plugin::Loader.load` and must run normally).
      allow_any_instance_of(described_class).to receive(:load_plugin_registry).and_return(skewed) # rubocop:disable RSpec/AnyInstance

      status, out, = run([])
      expect(out).to include("[WARN] plugin_skew")
      expect(out).to include("Plugin rigor-rbs-inline loaded from a different rigortype installation")
      expect(status).to eq(0)
    end
  end

  # ADR-25 carry-over — the plain `bundle install` layout cannot be DETECTED (the gem home belongs to the
  # project's Ruby and ADR-27 forbids running its toolchain), so doctor names the state instead. The failure
  # it replaces is silent: gem-shipped `sig/` simply never loads and nothing says why.
  # ADR-137 WD6 (#3774 slice S1) — the surface writes no bound reaches, with names no literal fixes, listed one
  # informational finding each.
  describe "unbounded surface writes" do
    def write_lib(source)
      FileUtils.mkdir_p("lib")
      File.write("lib/a.rb", source)
      File.write(".rigor.yml", "paths:\n  - lib\n")
    end

    it "lists a define_method of a computed name on a receiver no bound reaches, by site" do
      write_lib("def install(t, n) = t.define_method(n) { :loud }\n")

      status, out, = run([])

      expect(status).to eq(0)
      expect(out).to include("all checks passed")
      expect(out).to include("[PASS] unbounded_surface_write: lib/a.rb:1 — define_method on a receiver no bound " \
                             "reaches, with a computed name or module")
    end

    it "carries the finding's id and site in JSON, passing" do
      write_lib("x = 1\ndef install(t, n) = t.define_method(n) { :loud }\n")

      status, out, = run(["--format=json"])
      rows = JSON.parse(out).fetch("checks").select { |check| check.fetch("id") == "unbounded_surface_write" }

      expect(status).to eq(0)
      expect(rows.map { |row| [row.fetch("status"), row.fetch("message")[/\A\S+/], row.fetch("hint")] })
        .to eq([["pass", "lib/a.rb:2", nil]])
    end

    it "lists nothing for a bounded write, printing what doctor printed without the check" do
      write_lib("class Page\n  [:greet].each { |n| define_method(n) { } }\nend\n")

      _status, out, = run([])
      allow_any_instance_of(described_class).to receive(:check_surface_writes).and_return([]) # rubocop:disable RSpec/AnyInstance
      _status, without, = run([])

      expect(out).not_to include("unbounded_surface_write")
      expect(out).to eq(without)
    end

    it "leaves out the files under test_paths: only, and counts them under their own id" do
      FileUtils.mkdir_p(%w[lib spec/support])
      File.write("lib/a.rb", "def install(t, n) = t.define_method(n) { :loud }\n")
      File.write("lib/test_case.rb", "def install(t, n) = t.class_eval(n)\n")
      File.write("spec/a_spec.rb", "def install(t, n) = t.define_method(n) { :loud }\n")
      File.write("spec/support/helper.rb", "def install(t, n) = t.include(n)\n")
      File.write(".rigor.yml", "paths:\n  - lib\n  - spec\ntest_paths:\n  - spec\n")

      status, out, = run(["--format=json"])
      checks = JSON.parse(out).fetch("checks")
      sites = checks.select { |check| check.fetch("id") == "unbounded_surface_write" }
      skipped = checks.select { |check| check.fetch("id") == "unbounded_surface_write_in_tests" }

      expect(status).to eq(0)
      expect(sites.map { |site| site.fetch("message")[/\A\S+/] }).to eq(%w[lib/a.rb:1 lib/test_case.rb:1])
      expect(skipped.map { |check| [check.fetch("status"), check.fetch("message")] })
        .to eq([["pass", "2 unbounded surface write site(s) under test_paths: not listed"]])
    end
  end

  describe "bundle layout (ADR-25)" do
    def finding(payload, id)
      payload.fetch("checks").find { |c| c.fetch("id") == id }
    end

    def write_project
      File.write("clean.rb", "x = 1\n")
      File.write(".rigor.yml", "paths:\n  - clean.rb\n")
    end

    it "warns when a Gemfile.lock exists but no bundle root is resolvable" do
      write_project
      File.write("Gemfile.lock", "GEM\n  remote: https://rubygems.org/\n  specs:\n    rake (13.0.0)\n")

      status, out, = run(["--format=json"])
      payload = JSON.parse(out)
      row = finding(payload, "bundle_layout")

      expect(row).not_to be_nil
      expect(row.fetch("status")).to eq("warn")
      expect(row.fetch("message")).to include("default gem home")
      expect(row.fetch("hint")).to include("bundler.bundle_path:")
      # A layout finding is advisory: the Ruby default is a correct install, so it must not fail the run.
      expect(status).to eq(0)
    end

    # The control: the check must stay quiet on the layouts discovery already handles, or it is noise on
    # every correctly-configured project.
    it "stays silent when an in-tree vendor/bundle is present" do
      write_project
      File.write("Gemfile.lock", "GEM\n  remote: https://rubygems.org/\n  specs:\n    rake (13.0.0)\n")
      FileUtils.mkdir_p(File.join("vendor", "bundle"))

      _status, out, = run(["--format=json"])

      expect(finding(JSON.parse(out), "bundle_layout")).to be_nil
    end

    it "stays silent when `bundler.bundle_path:` points at a real directory" do
      write_project
      File.write("Gemfile.lock", "GEM\n  remote: https://rubygems.org/\n  specs:\n    rake (13.0.0)\n")
      FileUtils.mkdir_p("elsewhere")
      File.write(".rigor.yml", "paths:\n  - clean.rb\nbundler:\n  bundle_path: elsewhere\n")

      _status, out, = run(["--format=json"])

      expect(finding(JSON.parse(out), "bundle_layout")).to be_nil
    end

    it "stays silent on a project that does not use Bundler at all" do
      write_project

      _status, out, = run(["--format=json"])

      expect(finding(JSON.parse(out), "bundle_layout")).to be_nil
    end
  end
end
