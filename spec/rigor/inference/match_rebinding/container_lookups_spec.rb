# frozen_string_literal: true

require "spec_helper"
require "prism"

# The pass that settles a loop's head keeps the match globals past a lookup on a proven Array or Hash, and no other
# reader does. Every program was run under the Flake's Ruby, which gave the value its comment names.
RSpec.describe Rigor::Inference::MatchRebinding::ContainerLookups, type: :runner do
  let(:combinator) { Rigor::Type::Combinator }

  # What each program's `dump_type` read, by the name of the method it is in.
  def dumped(source)
    source = "require \"rigor/testing\"\ninclude Rigor::Testing\n#{source}"
    lines = source.lines
    analyze(source).diagnostics.filter_map do |diagnostic|
      next unless diagnostic.message.start_with?("dump_type: ")

      [lines.first(diagnostic.line).grep(/\A\s*def /).last[/def (\w+)/, 1].to_sym,
       diagnostic.message.delete_prefix("dump_type: ")]
    end.to_h
  end

  # One method per entry: a match, `setup`, and a loop that reads `$1` and then runs `lookup`. A lookup the pass takes
  # for a match gives the head up, and `$1` reads `Dynamic[top]` there.
  def loops(lookups)
    lookups.map do |name, (setup, lookup)|
      <<~RUBY
        def #{name}(line, i, param)
          return unless line =~ /^(\\w+):/
          #{setup}
          for _ in [0, 1]
            dump_type($1)
            #{lookup}
          end
        end
      RUBY
    end.join
  end

  def kept(source) = dumped(source).select { |_, type| type == "String" }.keys

  def given_up(source) = dumped(source).select { |_, type| type == "Dynamic[top]" }.keys

  it "keeps a loop's head past each lookup of an Array or a Hash" do
    lookups = {
      index_read: ["items = %w[a b]", "items[i]"],
      array_slice: ["items = %w[a b]", "items.slice(i)"],
      array_index: ["items = %w[a b]", "items.index(i)"],
      array_rindex: ["items = %w[a b]", "items.rindex(i)"],
      hash_read: ["items = { 0 => 1 }", "items[i]"],
      hash_slice: ["items = { 0 => 1 }", "items.slice(i)"],
      hash_store: ["items = { /x/ => 1 }", "items[/x/] = i"],
      argument: ["items = %w[a b]", "puts items[i]"],
      stored_argument: ["items = %w[a b]", "puts(items[i] = 'x')"],
      assigned: ["items = %w[a b]", "v = items[i]; puts v.inspect"]
    }

    expect(kept(loops(lookups))).to eq(lookups.keys)
  end

  it "keeps it for every carrier of an Array or a Hash, and a union of them" do
    lookups = {
      nominal_array: ["items = String(line).chars", "items[i]"],
      nominal_hash: ["items = String(line).chars.tally", "items[i]"],
      non_empty: ["items = String(line).chars; return if items.empty?", "items[i]"],
      constant: ["i += 0", "TABLE[i]"],
      union: ["items = i.zero? ? String(line).chars : { 0 => 'a' }", "items[i]"]
    }

    expect(kept("TABLE = %w[a b].freeze\n#{loops(lookups)}")).to eq(lookups.keys)
  end

  it "gives it up on a receiver that may be anything else" do
    lookups = {
      string: ["items = String(line)", "items[i]"],
      untyped: ["i += 0", "param[i]"],
      may_be_nil: ["items = i > 5 ? nil : String(line).chars", "items[i]"],
      may_be_string: ["items = i > 5 ? String(line) : String(line).chars", "items[i]"],
      another_method: ["items = %w[a b]", "items.partition(i) { true }"]
    }

    expect(given_up(loops(lookups))).to eq(lookups.keys)
  end

  it "gives it up where the project defines the method on the class, a subclass or a refinement" do
    definitions = <<~RUBY
      class Array
        def [](*) = first
      end
      class Row < Hash
        def slice(*) = self
      end
      module Ref
        refine(Array) { def index(*) = 0 }
      end
    RUBY
    lookups = {
      reopened: ["items = %w[a b]", "items[i]"],
      subclassed: ["items = { 0 => 1 }", "items.slice(i)"],
      refined: ["items = %w[a b]", "items.index(i)"],
      subclass_receiver: ["items = Row.new", "items[i]"],
      other_name: ["items = %w[a b]", "items.rindex(i)"]
    }
    source = "#{definitions}#{loops(lookups)}"

    expect(given_up(source)).to eq(%i[reopened subclassed refined subclass_receiver])
    expect(kept(source)).to eq(%i[other_name])
  end

  def lookups_outside_the_pass = <<~'RUBY'
    def straight(line, i)
      return unless line =~ /^(\w+):/
      items = %w[a b]
      items[i]
      dump_type($1)
    end

    def in_body(line, i)
      return unless line =~ /^(\w+):/
      items = %w[a b]
      for _ in [0, 1]
        items[i]
        dump_type($1)
      end
    end

    def in_predicate(line, i)
      return unless line =~ /^(\w+):/
      items = %w[a b]
      while items[i += 1]
        dump_type($1)
      end
    end

    def callee(line, i)
      return unless line =~ /^(\w+):/
      items = %w[a b]
      items[i]
      dump_type($1)
    end

    def caller_of_it(line)
      return unless line =~ /^(\w+):/
      for i in [0, 1]
        callee("ab:", i)
      end
    end
  RUBY

  # Outside the pass the lookup forgets by its name: in straight-line code, in the body of a loop whose head the pass
  # kept, and in a method the pass calls. Ruby: `straight("ab:", 0)` and `in_body("ab:", 0)` read "ab",
  # `callee("ab:", 0)` too.
  it "forgets by the name everywhere but in the pass" do
    names = %i[straight in_body in_predicate callee]

    expect(dumped(lookups_outside_the_pass)).to eq(names.to_h { |name| [name, "String?"] })
  end

  def nil_head_loops = <<~'RUBY'
    def in_argument(line, items, pat)
      line = "#{line}"
      return if line =~ /(\d+)/
      out = []
      table = %w[a b]
      for i in [0, 1]
        out << $1.upcase if i > 0
        table.index(items[i][pat])
      end
      out
    end

    def in_default_block(line, items, pat)
      line = "#{line}"
      return if line =~ /(\d+)/
      out = []
      table = Hash.new { |hash, key| hash[key] = key[pat] }
      for i in [0, 1]
        out << $1.upcase if i > 0
        table[items[i]]
      end
      out
    end

    def optional(line, items)
      return unless line =~ /^(\w+)(:\d+)?/
      out = []
      for i in [0]
        port = $~[2]
        port.upcase
        out << "K"
        %w[a b][i]
      end
      out
    end
  RUBY

  # The pass cannot see the match in the argument or the default block, and a head kept `nil` would report the read
  # Ruby runs with the `$1` of the pass before. Ruby: `in_argument("ab", %w[z z], /(z)/)` and
  # `in_default_block("ab", %w[z zz], /(z)/)` => ["Z"], `optional("ab:1", %w[a])` => ["K"].
  it "gives the head up where a match global bound there may be `nil`" do
    expect(analyze(nil_head_loops).diagnostics.map(&:message)).to be_empty
  end

  # The report master makes, on a program Ruby runs: `straight_array("a:", 1)` => "A".
  it "still reports a copy of `$1` past a lookup in straight-line code" do
    result = analyze(<<~'RUBY')
      def straight_array(line, n)
        return unless line =~ /^(\w+):/
        items = %w[a b]
        items[n]
        name = $1
        name.upcase
      end
    RUBY

    expect(result.diagnostics.map { |diagnostic| diagnostic.rule.to_s }).to eq(["call.possible-nil-receiver"])
  end

  # A lookup whose argument, or whose Hash's default block, runs a match does rebind `$~`. Keeping `$1` there would fold
  # the test to the arm Ruby does not take. Ruby: `sv_col("ab:c", /(z)/)` and `sv_memo("ab:c", /(z)/)` => [nil, "NONE"].
  it "does not fold a test of `$1` past a lookup that ran a match of its own" do
    result = analyze(<<~'RUBY')
      COLS = %w[id name age].freeze

      def sv_col(line, sep)
        return unless line =~ /^(\w+):/
        col = COLS.index(line[sep])
        width = $1 ? 4 : "none"
        [col, width.upcase]
      end

      def sv_memo(line, sep)
        cache = Hash.new { |h, k| h[k] = k[sep] }
        return unless line =~ /^(\w+):/
        cell = cache[line]
        width = $1 ? 4 : "none"
        [cell, width.upcase]
      end
    RUBY

    expect(result.diagnostics.map(&:message)).to be_empty
  end

  describe ".classes" do
    let(:array) { combinator.nominal_of("Array") }
    let(:hash) { combinator.nominal_of("Hash") }
    let(:string) { combinator.nominal_of("String") }

    it "names the classes of a proven Array or Hash" do
      shapes = {
        array => ["Array"], hash => ["Hash"],
        combinator.tuple_of(string) => ["Array"],
        combinator.difference(array, combinator.tuple_of) => ["Array"],
        combinator.refined(hash, :probe) => ["Hash"],
        combinator.union(array, hash) => %w[Array Hash],
        combinator.intersection(array, combinator.nominal_of("Comparable")) => ["Array"]
      }

      expect(shapes.keys.map { |type| described_class.classes(type)&.sort }).to eq(shapes.values)
    end

    it "is nil for anything a value of the type may be besides" do
      others = [string, combinator.untyped, combinator.nominal_of("Set"), combinator.constant_of(nil),
                combinator.union(array, string), combinator.union(array, combinator.constant_of(nil)), nil]

      expect(others.map { |type| described_class.classes(type) }).to all(be_nil)
    end
  end

  describe ".widest" do
    it "is the class with every element read as the one given, and nil for a union or anything else" do
      element = combinator.untyped
      array = combinator.nominal_of("Array")
      hash = combinator.nominal_of("Hash")

      expect(described_class.widest(combinator.tuple_of(array), element))
        .to eq(combinator.nominal_of("Array", type_args: [element]))
      expect(described_class.widest(hash, element)).to eq(combinator.nominal_of("Hash", type_args: [element, element]))
      expect(described_class.widest(combinator.union(array, hash), element)).to be_nil
      expect(described_class.widest(combinator.nominal_of("String"), element)).to be_nil
    end
  end
end
