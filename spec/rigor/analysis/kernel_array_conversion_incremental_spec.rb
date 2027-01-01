# frozen_string_literal: true

require "spec_helper"
require "tmpdir"

# Issue #4544 — `Array(x)` asks whether anything on `x`'s ancestry converts, so a warm run has to re-check the reader
# when another file changes the answer. The oracle is a full `--no-cache` run of the same tree, as for #4160.
RSpec.describe "Array() over a value that converts — incremental (#4544)" do
  def configuration(dir)
    Rigor::Configuration.new("paths" => [dir])
  end

  def shared_environment
    @shared_environment ||= Rigor::Environment.for_project
  end

  def session_for(dir)
    Rigor::Analysis::IncrementalSession.new(
      configuration: configuration(dir), paths: [dir], environment: shared_environment
    )
  end

  def types(diagnostics)
    diagnostics.select { |d| d.rule == "dump.type" }.map { |d| d.message.sub("dump_type: ", "") }.sort
  end

  def full_run(dir)
    runner = Rigor::Analysis::Runner.new(
      configuration: configuration(dir), cache_store: nil, environment: shared_environment
    )
    types(guarded_run(runner).diagnostics)
  end

  # `sources` by file name; nil removes the file.
  def write(dir, sources)
    sources.each do |name, source|
      path = File.join(dir, name)
      source.nil? ? FileUtils.rm(path) : File.write(path, source)
    end
  end

  readers = {
    "directly" => ->(value) { { "a.rb" => "Rigor.dump_type(Array(#{value}))\n" } },
    "through another file's method" => lambda do |value|
      { "a.rb" => "Rigor.dump_type(Maker.new.make)\n",
        "maker.rb" => "class Maker\n  def make\n    Array(#{value})\n  end\nend\n" }
    end
  }

  leaf = "class Leaf < Base\n  def leaf = 1\nend\n"
  unknown = "Array[Dynamic[top]]"
  {
    "a superclass gains a to_a" =>
      ["Leaf.new", { "c.rb" => leaf, "b.rb" => "class Base\n  def b = 1\nend\n" },
       { "b.rb" => "class Base\n  def b = 1\n  def to_a = [1]\nend\n" }, "Array[Leaf]", unknown],
    "a superclass with an empty body gains a to_a" =>
      ["Leaf.new", { "c.rb" => leaf, "b.rb" => "class Base\nend\n" },
       { "b.rb" => "class Base\n  def to_a = [1]\nend\n" }, "Array[Leaf]", unknown],
    "a mixed-in module includes Enumerable" =>
      ["Leaf.new", { "c.rb" => "class Leaf\n  include Mix\nend\n", "b.rb" => "module Mix\n  def m = 1\nend\n" },
       { "b.rb" => "module Mix\n  include Enumerable\n  def m = 1\nend\n" }, "Array[Leaf]", unknown],
    "a new file reopens the class with Enumerable" =>
      ["Leaf.new", { "c.rb" => "class Leaf\n  def leaf = 1\nend\n" },
       { "b.rb" => "class Leaf\n  include Enumerable\nend\n" }, "Array[Leaf]", unknown],
    "a new file reopens the superclass with Enumerable" =>
      ["Leaf.new", { "c.rb" => leaf, "b.rb" => "class Base\n  def b = 1\nend\n" },
       { "d.rb" => "class Base\n  include Enumerable\nend\n" }, "Array[Leaf]", unknown],
    "a new file shadows a mixin RBS knows" =>
      ["Ns::Leaf.new", { "c.rb" => "module Ns\n  class Leaf\n    include Comparable\n  end\nend\n" },
       { "b.rb" => "module Ns\n  module Comparable\n    include Enumerable\n  end\nend\n" },
       "Array[Ns::Leaf]", unknown],
    "a new file mixes Enumerable in through a variable" =>
      ["Leaf.new", { "c.rb" => "class Leaf\n  def leaf = 1\nend\n" },
       { "b.rb" => "k = Leaf\nk.include(Enumerable)\n" }, "Array[Leaf]", unknown],
    "a new file writes Object#to_a" =>
      ["1", {}, { "b.rb" => "class Object\n  def to_a = [:x]\nend\n" }, "Array[1]", unknown],
    "a new file writes Range#to_a" =>
      ["(1..3)", {}, { "b.rb" => "class Range\n  def to_a = [:x]\nend\n" }, "[1, 2, 3]", unknown],
    "a Data gains a to_a" =>
      ["Leaf.new(a: 1)", { "b.rb" => "Leaf = Data.define(:a)\n" },
       { "b.rb" => "Leaf = Data.define(:a) do\n  def to_a = [1]\nend\n" }, "[Leaf(a: 1)]", unknown]
  }.each do |change, (value, before, after, wrapped, converted)|
    readers.each do |label, reader|
      it "agrees with a full run when #{change}, and when that goes (read #{label})" do
        Dir.mktmpdir do |dir|
          write(dir, reader.call(value).merge(before))
          session = session_for(dir)
          first = types(guarded_baseline(session))
          expect(first).to eq(full_run(dir))
          # The RBS overload a Data takes answers `[Dynamic[top]]` inside a method, so the spelling is read directly.
          label == "directly" ? expect(first).to(eq([wrapped])) : expect(first).not_to(eq([converted]))

          write(dir, after)
          expect(types(guarded_recheck(session).diagnostics)).to eq([converted])
          expect(full_run(dir)).to eq([converted])

          write(dir, after.to_h { |name, _| [name, before[name]] })
          expect(types(guarded_recheck(session).diagnostics)).to eq(first)
          expect(full_run(dir)).to eq(first)
        end
      end
    end
  end

  # `self` is typed with no `.new`, whose own lookup of `initialize` files the same edges.
  {
    "reopens the superclass" => ["Leaf", "class Leaf < Base", "class Base\n  include Enumerable\nend\n"],
    "shadows a mixin RBS knows" =>
      ["Ns::Leaf", "module Ns\n  class Leaf\n    include Comparable",
       "module Ns\n  module Comparable\n    include Enumerable\n  end\nend\n"]
  }.each do |change, (name, header, added)|
    it "agrees with a full run over self when a new file #{change}" do
      Dir.mktmpdir do |dir|
        write(dir, "a.rb" => "#{header}\n  def me = Rigor.dump_type(Array(self))\n#{"end\n" * name.split("::").size}",
                   "b.rb" => "class Base\n  def b = 1\nend\n")
        session = session_for(dir)
        expect(types(guarded_baseline(session))).to eq(["Array[#{name}]"])

        write(dir, "d.rb" => added)
        expect(types(guarded_recheck(session).diagnostics)).to eq(full_run(dir))
        expect(full_run(dir)).to eq([unknown])
      end
    end
  end

  it "does not re-check the reader when a file adds a class off the value's ancestry" do
    Dir.mktmpdir do |dir|
      write(dir, "a.rb" => "Rigor.dump_type(Array(Leaf.new))\n", "c.rb" => "class Leaf\n  def leaf = 1\nend\n")
      session = session_for(dir)
      guarded_baseline(session)

      write(dir, "b.rb" => "class Other\n  include Enumerable\n  def other = 1\nend\n")
      expect(guarded_recheck(session).affected).not_to include(File.join(dir, "a.rb"))
    end
  end
end
