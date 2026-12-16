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

  it "keeps the `nil` when a subclass the file declares, directly or not, defines a callee" do
    source = "class Base\ndef initialize; configure; end\ndef configure; @limit = 10; end\ndef r; @limit; end\nend\n" \
             "class Mid < Base; end\nclass Leaf < Mid; def configure; end; end\n" \
             "class Other\ndef initialize; configure; end\ndef configure; @x = 1; end\ndef r; @x; end\nend\n" \
             "class Unrelated; def configure; end; end\n"

    expect(seeds(source)).to include("Base" => { :@limit => "10?" }, "Other" => { :@x => "1" })
  end

  it "reads each subclass by its nesting, and its superclass by its last segment" do
    root = Prism.parse("module M\nclass A < ::X::B; end\nend\nclass C < M::A; end\nclass D; end\n").value

    table = described_class.subclass_table(root)

    expect(table).to eq("B" => ["M::A"], "A" => ["C"])
    expect(described_class.descendants("Q::B", table)).to eq(%w[M::A C])
  end
end
