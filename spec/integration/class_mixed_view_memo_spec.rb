# frozen_string_literal: true

require "spec_helper"
require "tmpdir"

# Issue #3831 — the `:class_mixed` mark's two scans of the whole envelope table (`ClassMixed.build`, `build_on`) are
# held per discovery index (`class-mixed view`). In the flavor bucket they were rebuilt for every chain an audit
# recomputation builds, since a recomputation reads a fresh bucket: about four million scans on `rigor check lib`, which
# doubled CI's memo-audit job. A recomputation now reads the stored pair, and a hit outside one is still checked
# against a fresh scan.
RSpec.describe "the class-mixed view under the memo audit (#3831)", type: :runner do
  around do |example|
    Rigor::Inference::MemoAudit.enable!
    example.run
  ensure
    Rigor::Inference::MemoAudit.disable!
  end

  let(:tree) do
    {
      "loud.rb" => "module Loud\n  def greet = :loud\nend\n",
      "page.rb" => "class Page\n  def greet = :page\n  def title = :t\nend\n",
      "mix.rb" => "k = Page\nk.prepend(Loud)\n",
      "use.rb" => <<~RUBY
        class Book
          def title = :b
        end
        Page.new.title
        Page.new.title
        Book.new.title
        Book.new.title
      RUBY
    }
  end

  def analyse
    Dir.mktmpdir do |dir|
      tree.each { |name, source| File.write(File.join(dir, name), source) }
      session = Rigor::Analysis::IncrementalSession.new(
        configuration: Rigor::Configuration.new("paths" => [dir]), paths: [dir],
        environment: Rigor::Environment.for_project
      )
      guarded_baseline(session)
    end
  end

  it "scans the envelope table in no audit recomputation, and checks the view's hits outside them" do
    audit = Rigor::Inference::MemoAudit
    builds = Hash.new(0)
    checks = 0
    in_view_check = false
    allow(Rigor::Scope::ResolutionChain::ClassMixed).to receive(:build).and_wrap_original do |original, *args|
      kind = :view_check if in_view_check
      builds[kind || (audit.suspended? ? :recomputation : :miss)] += 1
      original.call(*args)
    end
    allow(audit).to receive(:check).and_wrap_original do |original, label, *rest, &block|
      next original.call(label, *rest, &block) unless label == "class-mixed view" && !audit.suspended?

      checks += 1
      in_view_check = true
      begin
        original.call(label, *rest, &block)
      ensure
        in_view_check = false
      end
    end
    analyse
    expect(builds[:recomputation]).to eq(0), builds.inspect
    expect(checks).to be_positive
    expect(builds[:view_check]).to eq(checks)
  end

  # A recomputation that meets the view before any miss stored it computes the pair without storing it: the next read
  # outside a recomputation is still a miss, which the key audit judges.
  it "stores no view a recomputation computes" do
    audit = Rigor::Inference::MemoAudit
    class_mixed = Rigor::Scope::ResolutionChain::ClassMixed
    base = Rigor::Scope.empty
    scope = base.with_discovery(
      base.discovery.with(discovered_parameter_envelopes: {}, contested_discovered_parameter_envelopes: {})
    )
    misses = 0
    allow(audit).to receive(:key_audit).and_wrap_original do |original, label, *rest, &block|
      misses += 1 if label == "class-mixed view" && !audit.suspended?
      original.call(label, *rest, &block)
    end
    audit.suspended { class_mixed.view(scope) }
    class_mixed.view(scope)
    expect(misses).to eq(1)
  end
end
