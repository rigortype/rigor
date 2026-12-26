# frozen_string_literal: true

require "tmpdir"

# Issue #4396 — Ruby 4.1's core `Thread::Monitor` (with `Monitor` as its alias).
#
# No rbs release through 4.3 declares `Thread::Monitor` in core, so
# `Thread::Monitor.new` read as `Dynamic[top]` and a typo such as
# `Thread::Monitor.new.bogus` stayed silent. `data/core_overlay/monitor.rbs`
# declares the class on a `RigorCoreOverlay` module the class includes, and
# `data/effects/core.yml` carries the `Thread::Monitor:` spelling beside
# `Monitor:` (the catalogue looks the owner string up exactly, so both rows
# are needed even where RBS resolves one spelling to the other).
#
# rbs 4.4 declares the nine core methods itself (`enter`, `exit`,
# `mon_check_owner`, `mon_locked?`, `mon_owned?`, `new_cond`, `synchronize`,
# `try_enter`, `wait_for_cond`), so the overlay stands down there; the five
# `monitor`-library aliases (`mon_enter`, `mon_exit`, `mon_synchronize`,
# `mon_try_enter`, `try_mon_enter`) resolve from stdlib `monitor` once it
# loads, matching CRuby 4.1 where the core class carries nine methods and
# `lib/monitor.rb` reopens it with the five aliases.
#
# This file lives under `spec/rigor/environment` because that is what CI's
# "RBS compatibility (RBS 3.x)" job runs.
require "spec_helper"

RSpec.describe "Thread::Monitor (#4396)" do
  # Whether the running rbs declares `Thread::Monitor` in core itself (rbs 4.4+).
  def upstream_declares?
    Gem::Version.new(RBS::VERSION) >= Gem::Version.new("4.4")
  end

  describe "the RBS definition" do
    def loader(libraries)
      Rigor::Environment::RbsLoader.new(libraries: libraries)
    end

    it "is known with and without the monitor library loaded" do
      expect(loader([]).class_known?("Thread::Monitor")).to be(true)
      expect(loader(["monitor"]).class_known?("Thread::Monitor")).to be(true)
    end

    it "builds with the nine core methods" do
      methods = loader([]).instance_definition("Thread::Monitor")&.methods

      expect(methods).not_to be_nil
      expect(methods.keys).to include(:synchronize, :enter, :exit, :try_enter, :new_cond, :wait_for_cond,
                                      :mon_check_owner, :mon_locked?, :mon_owned?)
    end

    it "declares each method from the overlay's module, or from rbs core where it declares it" do
      methods = loader([]).instance_definition("Thread::Monitor")&.methods

      if upstream_declares?
        expect(methods[:synchronize]&.defined_in.to_s).to eq("::Thread::Monitor")
      else
        expect(methods[:synchronize]&.defined_in.to_s).to eq("::RigorCoreOverlay::Ruby41ThreadMonitor")
        expect(methods[:synchronize].defs.map { |d| d.member.location.buffer.name.to_s })
          .to all(end_with("data/core_overlay/monitor.rbs"))
      end
    end

    it "resolves the singleton (class-side) definition through .new" do
      expect(loader([]).singleton_method(class_name: "Thread::Monitor", method_name: :new)).not_to be_nil
    end
  end

  describe "a project sig/ that declares the class itself" do
    let(:sig_dir) { Dir.mktmpdir("rigor-thread-monitor-") }

    after { FileUtils.remove_entry(sig_dir) }

    def loader_with(signature)
      File.write(File.join(sig_dir, "monitor.rbs"), signature)
      Rigor::Environment::RbsLoader.new(libraries: [], signature_paths: [sig_dir])
    end

    # The overlay's module is an ancestor the project's member overrides: a direct declaration wins
    # without a `DuplicatedMethodDefinitionError`, on every rbs line. `mon_enter` is the probe because
    # rbs 4.4 declares `synchronize` in core itself, where a direct `def` is the standard duplicate.
    it "lets a project sig/ override an overlay member without a build failure" do
      definition = loader_with("class Thread::Monitor\n  def mon_enter: () -> Integer\nend\n")
                   .instance_definition("Thread::Monitor")

      expect(definition).not_to be_nil, "Thread::Monitor did not build"
      expect(definition.methods[:mon_enter].method_types.map(&:to_s)).to eq(["() -> ::Integer"])
    end
  end

  describe "inference", type: :runner do
    def undefined_lines(source)
      analyze(source).diagnostics.select { |d| d.qualified_rule == "call.undefined-method" }.map(&:line)
    end

    def dumped_types(source)
      result = analyze(%(require "rigor/testing"\ninclude Rigor::Testing\n#{source}))
      result.diagnostics.filter_map do |diagnostic|
        diagnostic.message.delete_prefix("dump_type: ") if diagnostic.message.start_with?("dump_type")
      end
    end

    # THE REPORTED FALSE NEGATIVE, as the issue wrote it: the receiver typed
    # `Dynamic[top]`, so the typo was silent.
    it "reports a typo on Thread::Monitor.new" do
      expect(undefined_lines(<<~RUBY)).to eq([1])
        Thread::Monitor.new.bogus
      RUBY
    end

    # Positive control: the class is not degraded to `Dynamic[top]` — the
    # block-passing call answers the block's type. (`Time.now.to_i`, not a
    # literal, so the dump reads `Integer` rather than a folded singleton.)
    it "types Thread::Monitor.new.synchronize { 1 } as Integer" do
      expect(dumped_types(<<~RUBY)).to eq(["Thread::Monitor", "Integer"])
        m = Thread::Monitor.new
        dump_type(m)
        dump_type(m.synchronize { Time.now.to_i })
      RUBY
    end

  end
end
