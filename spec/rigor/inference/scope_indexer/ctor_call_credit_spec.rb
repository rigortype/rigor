# frozen_string_literal: true

require "spec_helper"
require "prism"
require "rigor/inference/scope_indexer"

# ADR-58 WD3 amendment (#4011) — `ScopeIndexer::CtorCallCredit` adds to a class's `init_writes` the ivars `initialize`
# definitely assigns through a same-class call, unless code that runs during construction may read the ivar first or
# a subclass the file declares may override the callee. The examples read the class ivar index back as descriptions;
# what the credit adds is the missing read-before-write `nil`. The cases WD3's own suffix analysis decides are pinned
# in `class_ivar_index_spec.rb`.
RSpec.describe Rigor::Inference::ScopeIndexer::CtorCallCredit do
  def seeds(source)
    table = Rigor::Inference::ScopeIndexer::ClassIvarIndex.build_class_ivar_index(Prism.parse(source).value,
                                                                                  Rigor::Scope.empty)
    table.transform_values { |entries| entries.transform_values(&:describe) }
  end

  def c(body) = seeds("class C\n#{body}\nend\n").fetch("C", {})

  it "credits a callee that writes first, and a read in a method called after the assigning one" do
    expect(c("def initialize; reset; report; end\ndef reset; @n = 0; end\ndef report; puts @n; end\ndef r; @n; end"))
      .to eq(:@n => "0")
  end

  # Each runs while the ivar is still nil: Ruby takes the `else` side of each guard on the first call.
  it "keeps the `nil` when the callee reads the ivar before its own write" do
    body = "def initialize; reset; again; gen; end\ndef reset; log(@count) if @count; @count = 0; end\n" \
           "def again; @flag ? stop : nil; @flag = true; end\ndef gen; @g = @g ? :again : :first; end\n" \
           "def log(m) = m\ndef r; @count; @flag; @g; end"

    expect(c(body)).to eq(:@count => "0?", :@flag => "true?", :@g => ":again | :first | nil")
  end

  it "keeps the `nil` when `initialize`, or a method it calls first, reads the ivar before the assigning call" do
    body = "def initialize; seen = @n; setup; reset; end\ndef setup; puts 1 if @m; end\n" \
           "def reset; @n = 0; @m = 1; end\ndef r; @n; @m; end"

    expect(c(body)).to eq(:@n => "0?", :@m => "1?")
  end

  it "keeps the `nil` when a callee the assigning one calls reads the ivar first" do
    body = "def initialize; reset; end\ndef reset; check; @n = 0; end\ndef check; puts 1 if @n; end\ndef r; @n; end"

    expect(c(body)).to eq(:@n => "0?")
  end

  it "keeps the `nil` for a class the file subclasses, by either spelling, or prepends a module to" do
    source = "class Base\ndef initialize; configure; end\ndef configure; @limit = 10; end\ndef r; @limit; end\nend\n" \
             "class Leaf < Base; define_method(:configure) {}; end\n" \
             "class Anon\ndef initialize; configure; end\ndef configure; @a = 1; end\ndef r; @a; end\nend\n" \
             "Quiet = Class.new(Anon) { def configure; end }\n" \
             "class Pre\nprepend Hook\ndef initialize; configure; end\ndef configure; @p = 1; end\n" \
             "def r; @p; end\nend\n" \
             "class Other\ndef initialize; configure; end\ndef configure; @x = 1; end\ndef r; @x; end\nend\n"

    expect(seeds(source)).to include("Base" => { :@limit => "10?" }, "Anon" => { :@a => "1?" },
                                     "Pre" => { :@p => "1?" }, "Other" => { :@x => "1" })
  end

  # Each passes control to code the def table does not show, which may read the ivar while it is still nil.
  it "keeps the `nil` when construction runs `super`, `yield`, a reflective call, or hands `self` on" do
    body = "def initialize; reset; end\ndef reset; send(:check); method(:check).call; Helper.run(self); " \
           "@n = 0; end\ndef check; end\ndef r; @n; end"
    init = "def initialize; super; yield; load; end\ndef load; @m = 1; end\ndef r; @m; end"

    expect(c(body)).to eq(:@n => "0?")
    expect(c(init)).to eq(:@m => "1?")
  end

  it "keeps the `nil` when `initialize` or a callee it reaches is a possible def" do
    body = "def initialize; end\nif ENV['X']\ndef initialize; reset; end\nend\ndef reset; @n = 0; end\ndef r; @n; end"
    callee = "def initialize; reset; end\ndef reset; end\nif ENV['X']\ndef reset; @m = 0; end\nend\ndef r; @m; end"

    expect(c(body)).to eq(:@n => "0?")
    expect(c(callee)).to eq(:@m => "0?")
  end

  it "reads the classes a file extends by their last segment" do
    root = Prism.parse("module M\nclass A < ::X::B\nprepend Q\nend\nend\nK = Class.new(M::C)\nD.prepend(Q)\n").value

    expect(described_class.extended_names(root)).to eq(Set["B", "A", "C", "D"])
  end
end
