# frozen_string_literal: true

# Issue #1665 — `data/core_overlay/proc.rbs` declares Ruby 4.1's `Proc#refined` through a module `Proc` includes, on
# rbs < 4.4. rbs 4.4.0 declares the method itself, so the file stands down there (issue #4177). Its declaration answers
# `Proc` where CRuby answers the receiver's class, so `proc_rbs44.rbs` prepends a `-> self` arm (issue #4189).
#
# This half lives under `spec/rigor/environment` because that is what CI's "RBS compatibility (RBS 3.x)" job runs:
# a broken overlay degrades `Proc`'s whole instance surface on that line. The inference half is in
# `spec/integration/proc_refined_spec.rb`.
require "spec_helper"

RSpec.describe "Proc#refined (core overlay)" do
  let(:upstream_line) { Gem::Version.new(RBS::VERSION) >= Gem::Version.new("4.4") }
  let(:loader) { Rigor::Environment::RbsLoader.new(libraries: []) }

  def proc_instance_methods
    loader.instance_definition("Proc")&.methods
  end

  it "declares the method once, from the core overlay on rbs < 4.4 and widened from rbs itself after" do
    method = proc_instance_methods&.[](:refined)

    expect(method).not_to be_nil
    files = method.defs.map { |definition| definition.member.location.buffer.name.to_s }
    if upstream_line
      expect(method.method_types.map(&:to_s)).to eq(["(*::Module) -> self", "(*::Module modules) -> ::Proc"])
      expect(files).to contain_exactly(
        end_with("/data/core_overlay/proc_rbs44.rbs"), a_string_matching(%r{/rbs-[^/]+/core/proc\.rbs\z})
      )
    else
      expect(method.method_types.map(&:to_s)).to eq(["(*::Module) -> self"])
      expect(files).to contain_exactly(end_with("/data/core_overlay/proc.rbs"))
    end
  end

  it "leaves Proc's upstream instance methods buildable" do
    expect(proc_instance_methods&.keys).to include(:call, :curry, :lambda?, :parameters, :refined)
  end

  # A project `sig/` may declare the method directly. Where the overlay supplies it, that `def` overrides the included
  # one instead of raising `DuplicatedMethodDefinitionError`, which would leave every `Proc` method `Dynamic[top]` and
  # the typo on the last line unreported.
  it "lets a direct signature of Proc#refined stand unless rbs declares the method too", type: :runner do
    sig = "class Proc\n  def refined: (*Module modules) -> Integer\nend\n"
    result = analyze(<<~RUBY, sig: { "proc.rbs" => sig })
      require "rigor/testing"
      include Rigor::Testing
      pr = proc { 1 }
      dump_type(pr.refined(Comparable))
      pr.refinedd
    RUBY
    summary = result.diagnostics.filter_map do |diagnostic|
      if diagnostic.message.start_with?("dump_type")
        diagnostic.message.delete_prefix("dump_type: ")
      elsif diagnostic.severity == :error
        diagnostic.qualified_rule
      end
    end

    if upstream_line
      # rbs 4.4 declares the method directly too, so the project's redeclaration duplicates it and `Proc` degrades.
      expect(summary).to eq(%w[Dynamic[top]])
    else
      expect(summary).to eq(%w[Integer call.undefined-method])
    end
  end
end
