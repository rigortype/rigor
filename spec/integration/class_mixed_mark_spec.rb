# frozen_string_literal: true

# Issue #3581 — an `include` or `prepend` outside a hook whose receiver is no constant and no lexical `self` mixes its
# module into a class the tables cannot name, so every chain carries the `:class_mixed` mark and a read of a name the
# module may answer declines. Each quiet row's Ruby behaviour was witnessed on Ruby 4.0.5: the program prints `fold`,
# so the condition Rigor used to call always falsey is true. Each reporting row's program prints nothing, so the
# warning is right: the module was not mixed into the class, or the name read is one the module does not define.
require "spec_helper"
require "fileutils"
require "tmpdir"

require "rigor/analysis/runner"
require "rigor/analysis/incremental_session"
require "rigor/cache/store"
require "rigor/cache/incremental_snapshot"
require "rigor/configuration"

RSpec.describe "an include or prepend on a receiver no table names (#3581)", type: :runner do
  around do |example|
    Dir.mktmpdir("rigor-class-mixed-") { |dir| Dir.chdir(dir) { example.run } }
  end

  let(:page) do
    <<~RUBY
      module Loud
        def greet = :loud
      end

      class Page
        def greet = :page
        def other = :page
        def run = greet
        def run2 = other
      end
    RUBY
  end

  def write(relative, contents)
    FileUtils.mkdir_p(File.dirname(relative))
    File.write(relative, contents)
  end

  def configuration
    Rigor::Configuration.new(Rigor::Configuration::DEFAULTS.merge("paths" => %w[lib], "workers" => 0))
  end

  def rows(diagnostics)
    diagnostics.select { |d| d.rule == "flow.always-truthy-condition" }.map { |d| [d.path, d.line] }.sort
  end

  def cold_rows
    rows(guarded_run(Rigor::Analysis::Runner.new(configuration: configuration, cache_store: nil), %w[lib]).diagnostics)
  end

  def check(source)
    write("lib/a.rb", page + source)
    cold_rows.map(&:last)
  end

  {
    "a local prepends" => "k = Page\nk.prepend(Loud)\nputs 'fold' if Page.new.run == :loud\n",
    "a block parameter prepends" => "[Page].each { |k| k.prepend(Loud) }\nputs 'fold' if Page.new.run == :loud\n",
    "a top-level method's parameter prepends" =>
      "def wire(k) = k.prepend(Loud)\nwire(Page)\nputs 'fold' if Page.new.run == :loud\n",
    "a class's method parameter prepends" =>
      "class Wirer\n  def wire(k) = k.prepend(Loud)\nend\nWirer.new.wire(Page)\nputs 'fold' if Page.new.run == :loud\n",
    "a local prepends through `send`" => "k = Page\nk.send(:prepend, Loud)\nputs 'fold' if Page.new.run == :loud\n"
  }.each do |shape, source|
    it "reads the module's name as open when #{shape}" do
      expect(check(source)).to be_empty
    end
  end

  it "reads an included module's name as open where it shadows the superclass's" do
    source = "class Base\n  def greet = :base\nend\nclass Sub < Base\n  def run = greet\nend\n" \
             "k = Sub\nk.include(Loud)\nputs 'fold' if Sub.new.run == :loud\n"

    expect(check(source)).to be_empty
  end

  it "reads the class side as open when a local prepends to a class's singleton class" do
    source = "class Page\n  def self.cm = :page\nend\nmodule Loud\n  def cm = :loud\nend\n" \
             "k = Page.singleton_class\nk.prepend(Loud)\nputs 'fold' if Page.cm == :loud\n"

    expect(check(source)).to be_empty
  end

  it "keeps folding a name the mixed-in module does not define" do
    expect(check("k = Page\nk.prepend(Loud)\nputs 'fold' if Page.new.run2 == :loud\n")).to eq([13])
  end

  it "reads no mixin from a local String's `prepend` of a string" do
    source = "s = +'abc'\nt = 'x'\ns.prepend(t)\ns.prepend('y')\nputs 'fold' if Page.new.run == :loud\n"

    expect(check(source)).to eq([15])
  end

  it "reads no mixin from an Array's `prepend` of a class" do
    expect(check("items = []\nitems.prepend(Page)\nputs 'fold' if Page.new.run == :loud\n")).to eq([13])
  end

  it "leaves a mixin hook's call on its own parameter to the hook reading" do
    source = "module Hooked\n  def self.included(base) = base.prepend(Loud)\nend\n" \
             "puts 'fold' if Page.new.run == :loud\n"

    expect(check(source)).to eq([14])
  end

  context "with --incremental" do
    def incremental_rows(paths)
      root = File.join(Dir.pwd, ".rigor", "cache")
      snapshot = Rigor::Cache::IncrementalSnapshot.new(root: root)
      fingerprint = Rigor::Cache::IncrementalSnapshot.fingerprint(configuration: configuration, roots: paths)
      session = Rigor::Analysis::IncrementalSession.new(configuration: configuration, paths: paths,
                                                        cache_store: Rigor::Cache::Store.new(root: root))
      diagnostics, warm = guarded_run_incremental(session, snapshot: snapshot, fingerprint: fingerprint)
      [rows(diagnostics), warm]
    end

    it "re-checks a reader in another file when a file gains the prepend" do
      write("lib/page.rb", page)
      write("lib/use.rb", "puts 'fold' if Page.new.run == :loud\n")
      write("lib/wire.rb", "x = 1\n")
      paths = %w[lib/page.rb lib/use.rb lib/wire.rb]
      expect(incremental_rows(paths)).to eq([[["lib/use.rb", 1]], false])

      write("lib/wire.rb", "k = Page\nk.prepend(Loud)\n")
      expect(incremental_rows(paths)).to eq([[], true])
      expect(cold_rows).to eq([])
    end
  end
end
