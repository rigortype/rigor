# frozen_string_literal: true

require "spec_helper"
require_relative "../../tool/surface_write_census"

# ADR-137 — the census's classification on small programs: the target, payload and kind of a write site, read
# from the text alone.
RSpec.describe SurfaceWriteCensus do
  let(:page) { "class Page; def greet = :page; end\n" }

  def cells(source) = described_class.of_sources("a.rb" => source).rows.map(&:cell)

  it "files no site for a plain def in a class body" do
    expect(cells(page)).to be_empty
  end

  {
    "a literal name written in the class's own body" =>
      ["class Page; define_method(:greet) { :loud }; end", "attributed/names/table"],
    "a computed name written in the class's own body" =>
      ["class Page; [:greet].each { |n| define_method(n) { :loud } }; end", "attributed/every/table"],
    "a string evaluated in the class's own body" =>
      ["class Page; class_eval 'def greet = :loud'; end", "attributed/every/streval"],
    "a constant the project declares" => ["%<page>sPage.define_method(:greet) { :loud }", "attributed/names/table"],
    "a constant the project does not declare" => ["Gem::Page.define_method(:greet) { :loud }", "external/names/table"],
    "a local whose every write is a constant" =>
      ["%<page>sk = Page\nk.define_method(:greet) { :loud }", "bounded/names/table"],
    "a local with a write the text cannot read" =>
      ["%<page>sk = pick\nk.define_method(:greet) { :loud }", "top/names/table"],
    "a parameter" => ["def install(k) = k.define_method(:greet) { :loud }", "top/names/table"],
    "a mixin hook's parameter" =>
      ["module Tpl; def self.included(base) = base.define_method(:greet) { :loud }; end", "bounded/names/table"],
    "a class made at the site" => ["k = Class.new\nk.define_method(:greet) { :loud }", "attributed/names/table"],
    "a verb handed to a literal send" =>
      ["%<page>sPage.send(:define_method, :greet) { :loud }", "attributed/names/table"]
  }.each do |shape, (source, cell)|
    it "reads #{shape} as #{cell}" do
      expect(cells(format(source, page: page))).to eq([cell])
    end
  end

  it "reads a mixin's payload from what the project declares of the module" do
    declared = "module Plain; end\nmodule Hooked; def self.included(base) = nil; end\n#{page}"

    expect(cells("#{declared}Page.include(Plain)")).to eq(["attributed/names/include"])
    expect(cells("#{declared}Page.include(Hooked)")).to eq(["attributed/every/include"])
    expect(cells("#{declared}Page.include(Gem::Loud)")).to eq(["attributed/ext-mod/include"])
    expect(cells("#{declared}m = Plain\nPage.prepend(m)")).to eq(["attributed/every/prepend"])
  end

  it "reads a write on an object as a write on that object's singleton" do
    expect(cells("#{page}o = Page.new\no.extend(Gem::Loud)")).to eq(["bounded/ext-mod/objsingleton"])
    expect(cells("#{page}o = Page.new\ndef o.greet = :loud")).to eq(["bounded/names/objsingleton"])
    expect(cells("#{page}Page.extend(Gem::Loud)")).to eq(["attributed/ext-mod/extend"])
  end

  it "files the writes inside an opener's block on the opener's receiver, and nothing for the opener" do
    rows = described_class.of_sources("a.rb" => "#{page}Page.class_eval { def greet = :loud }").rows

    expect(rows.map { |row| [row.verb, row.cell, row.names] }).to eq([[:"def in block", "attributed/names/table",
                                                                       ["greet"]]])
  end

  # The opener's receiver is read as the walk stood outside the opener's own block: read inside it, a receiver
  # derived from `self` asks the block for the `self` it is itself computing.
  {
    "singleton_class.class_eval { attr_accessor :registry }" => ["singleton_of(lexical)", "bounded/names/objsingleton"],
    "(self).class_eval { attr_accessor :registry }" => ["lexical", "attributed/names/table"],
    "def go = self.class.class_eval { attr_accessor :registry }" =>
      ["self.class(class+subclasses)", "bounded/names/table"],
    "class << singleton_class; attr_accessor :registry; end" =>
      ["sclass(singleton_of(lexical))", "bounded/names/objsingleton"]
  }.each do |statement, (target, cell)|
    it "files `#{statement}` in a class body on #{target}" do
      rows = described_class.of_sources("a.rb" => "class Page\n  #{statement}\nend\n").rows

      expect(rows.select { |row| row.verb == :attr_accessor }.map { |row| [row.target, row.cell] })
        .to eq([[target, cell]])
    end
  end

  # The parameter is itself a write of the name the census cannot read, so the receiver is opaque; the census
  # still files the row as `bounded`, a coarseness of its target classes.
  it "reads the receiver of `tap` outside the block whose parameter shadows it" do
    rows = described_class.of_sources("a.rb" => "#{page}k = Page\nk.tap { |k| k.attr_accessor :registry }").rows

    expect(rows.map { |row| [row.target, row.cell] })
      .to eq([["blockparam(tap/then:TOP(local:opaque-write))", "bounded/names/table"]])
  end

  it "counts a computed send and a string eval beside the rows, not among them" do
    census = described_class.of_sources("a.rb" => "#{page}Page.send(verb, Loud)\neval('class Page; end')")

    expect([census.rows.size, census.computed_sends, census.string_evals]).to eq([0, 1, 1])
  end

  it "counts a hook called by hand" do
    census = described_class.of_sources("a.rb" => "module Tpl; end\n#{page}Tpl.included(Page)")

    expect(census.hook_calls).to eq(1)
  end

  it "leaves a prepend whose argument cannot be a module out of the unbounded rows" do
    census = described_class.of_sources("a.rb" => "s = name\ns.prepend('a')\ns.prepend(prefix)")

    expect(census.rows.map(&:cell)).to eq(%w[top/every/prepend top/every/prepend])
    expect(census.unbounded_rows.map(&:line)).to eq([3])
  end

  it "resolves a constant against every file of the project" do
    census = described_class.of_sources("a.rb" => page, "b.rb" => "Page.define_method(:greet) { :loud }")

    expect(census.rows.map { |row| [row.path, row.cell] }).to eq([["b.rb", "attributed/names/table"]])
  end

  it "renders a project's cells and the totals over several" do
    census = described_class.of_sources("a.rb" => "#{page}Page.define_method(:greet) { :loud }\npick.include(mod)")

    expect(described_class.render("demo", census)).to include(
      "## demo: files=1 classes=1 modules=0 hooked_modules=0 sites=2",
      "   attributed names=1 ext-mod=0 every=0",
      "   top        names=0 ext-mod=0 every=1",
      "   top by kind: include/every=1",
      "   top x every after the argument-kind exclusion: 1"
    )
    expect(described_class.totals([census, census])).to include(
      "projects=2 sites=4 attributed=2 (50.0%)", "top=2 (50.0%)",
      "top x every after the argument-kind exclusion: 2 in 2 projects"
    )
  end

  it "leaves test, vendored and sample directories out of a project" do
    paths = %w[lib/a.rb app/models/page.rb spec/a_spec.rb lib/x/test/a.rb vendor/a.rb]

    expect(paths.grep_v(described_class::TEST_PATHS)).to eq(%w[lib/a.rb app/models/page.rb])
  end
end
