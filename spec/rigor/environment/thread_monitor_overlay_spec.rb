# frozen_string_literal: true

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
# This file lives under `spec/rigor/environment` because that is what CI's
# "RBS compatibility (RBS 3.x)" job runs.
require "spec_helper"

RSpec.describe "Thread::Monitor (#4396)" do
  describe "the RBS definition" do
    def loader(libraries)
      Rigor::Environment::RbsLoader.new(libraries: libraries)
    end

    it "is known with and without the monitor library loaded" do
      expect(loader([]).class_known?("Thread::Monitor")).to be(true)
      expect(loader(["monitor"]).class_known?("Thread::Monitor")).to be(true)
    end

    it "builds with the overlay's surface" do
      methods = loader([]).instance_definition("Thread::Monitor")&.methods

      expect(methods).not_to be_nil
      expect(methods.keys).to include(:synchronize, :enter, :exit, :try_enter, :new_cond, :wait_for_cond,
                                      :mon_enter, :mon_synchronize)
    end

    it "declares synchronize on an overlay module the class includes" do
      method = loader([]).instance_definition("Thread::Monitor")&.methods&.[](:synchronize)

      expect(method&.defined_in.to_s).to eq("::RigorCoreOverlay::Ruby41ThreadMonitor")
      expect(method.defs.map { |d| d.member.location.buffer.name.to_s })
        .to all(end_with("data/core_overlay/monitor.rbs"))
    end

    it "resolves the singleton (class-side) definition through .new" do
      expect(loader([]).singleton_method(class_name: "Thread::Monitor", method_name: :new)).not_to be_nil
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

    # The overlay's module is an ancestor the project's member overrides: a
    # direct declaration wins without a `DuplicatedMethodDefinitionError`.
    it "lets a project sig/ declare Thread::Monitor itself without a build failure" do
      sig = <<~RBS
        class Thread::Monitor
          def synchronize: [T] () { () -> T } -> T
        end
      RBS
      result = analyze(<<~RUBY, sig: { "monitor.rbs" => sig })
        require "rigor/testing"
        include Rigor::Testing
        m = Thread::Monitor.new
        dump_type(m.synchronize { Time.now.to_i })
        m.bogus
      RUBY

      expect(result.diagnostics.map(&:qualified_rule)).not_to include(start_with("rbs.coverage"))
      expect(result.diagnostics.select { |d| d.qualified_rule == "call.undefined-method" }.map(&:line))
        .to eq([5])
      dumps = result.diagnostics.map(&:message).grep(/\Adump_type: /).map { |m| m.delete_prefix("dump_type: ") }
      expect(dumps).to eq(["Integer"])
    end
  end
end
