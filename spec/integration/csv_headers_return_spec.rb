# frozen_string_literal: true

require "spec_helper"

# Issue #4307 — `CSV.read` / `readlines` / `parse` / `parse_line` answer a `CSV::Table` / `CSV::Row` when `headers:`
# turns headers on, so the bundled no-headers answer reports on those programs; a call that may turn headers on answers
# `Dynamic[top]` instead. The rule is "Bundled CSV returns" in `docs/type-specification/rbs-extended.md`. Every Ruby
# value below is what csv 3.3.5 answers under Ruby 4.0 for a file `a,b\n1,2\n3,4\n` (`path`) and
# `src = "a,b\n1,2\n"`.
RSpec.describe "CSV headers: return (#4307)", type: :runner do
  def analyzed(source, sig: {})
    analyze(%(require "csv"\nrequire "rigor/testing"\ninclude Rigor::Testing\n#{source}), sig: sig)
  end

  def dumped(source)
    analyzed(source).diagnostics.filter_map do |diagnostic|
      diagnostic.message.delete_prefix("dump_type: ") if diagnostic.message.start_with?("dump_type")
    end
  end

  def reports(source, sig: {})
    # On rbs 3.x the preamble's top-level `include` reads as an unresolved top-level call.
    shown = analyzed(source, sig: sig).diagnostics.reject do |d|
      d.severity == :info || d.qualified_rule == "call.unresolved-toplevel"
    end
    shown.map { |d| [d.qualified_rule, d.message] }
  end

  def array = "Array[Array[String?]]"
  def unread = "Dynamic[top]"

  describe "off: the answer master gives" do
    it "answers an Array for a call whose headers are absent, false or nil" do
      expect(dumped(<<~RUBY)).to eq([array] * 6)
        def f(path, src)
          dump_type(CSV.read(path))                       # Array
          dump_type(CSV.read(path, headers: false))       # Array
          dump_type(CSV.read(path, headers: nil))         # Array
          dump_type(CSV.read(path, col_sep: ";"))         # Array
          dump_type(CSV.readlines(path))                  # Array
          dump_type(CSV.parse(src))                       # Array
        end
      RUBY
    end

    # A block given to `parse` makes Ruby answer nil; the block form is left as master answers it.
    it "keeps the Array for parse with a block and no headers, and the Array row for parse_line" do
      expect(dumped(<<~RUBY)).to eq([array, "Array[String?]"])
        def f(src)
          dump_type(CSV.parse(src) { |row| row })         # NilClass
          dump_type(CSV.parse_line("1,2"))                # Array
        end
      RUBY
    end

    # Type-based: the shape of a frozen hash is read for `off`, and a repeated key keeps the last value, which Ruby
    # does too (with a warning).
    it "reads a closed hash shape that turns headers off" do
      expect(dumped(<<~RUBY)).to eq([array, array])
        OFF = { col_sep: ";" }.freeze
        def f(path)
          dump_type(CSV.read(path, **OFF))                        # Array
          dump_type(CSV.read(path, headers: true, headers: false)) # Array
        end
      RUBY
    end

    it "still reports what an Array of rows does not answer" do
      expect(reports(<<~RUBY)).to eq(
        def f(path)
          CSV.read(path).no_such_method
        end
      RUBY
        [["call.undefined-method", "undefined method `no_such_method' for #{array}"]]
      )
    end
  end

  # The other overrides in the same table are not CSV calls, whatever their second argument is.
  it "does not read the options of an override that is not CSV's" do
    expect(dumped(<<~RUBY)).not_to eq([unread])
      require "json"
      def f(src) = dump_type(JSON.load(src, nil))                 # Object
    RUBY
  end

  describe "headers on or unreadable: Dynamic[top]" do
    it "answers Dynamic[top] for a headers value on each of the four methods" do
      expect(dumped(<<~RUBY)).to eq([unread] * 8)
        HDR = %w[a b].freeze
        def f(path, src, flag)
          dump_type(CSV.read(path, headers: true))                # CSV::Table
          dump_type(CSV.readlines(path, headers: %w[a b]))        # CSV::Table
          dump_type(::CSV.parse(src, headers: :first_row))        # CSV::Table
          dump_type(CSV.parse_line("1,2", headers: %w[x y]))      # CSV::Row
          dump_type(CSV.read(path, headers: flag))                # either
          dump_type(CSV.read(path, headers: HDR))                 # CSV::Table
          dump_type(CSV.parse(src, headers: true) { |row| row })  # NilClass
          opts = { headers: true }
          dump_type(CSV.read(path, **opts))                       # CSV::Table
        end
      RUBY
    end

    # Braced or String-keyed options and a second positional raise ArgumentError in Ruby; none is read as off.
    it "answers Dynamic[top] for a braced hash, a String key and a second positional" do
      expect(dumped(<<~RUBY)).to eq([unread] * 4)
        def f(path)
          dump_type(CSV.read(path, { headers: true }))            # ArgumentError
          dump_type(CSV.read(path, "headers" => true))            # ArgumentError
          dump_type(CSV.read(path, "r"))                          # ArgumentError
          dump_type(CSV.read(path, "r", col_sep: ";"))            # ArgumentError
        end
      RUBY
    end

    # A forwarded call reaches the tier as one `Dynamic` argument, so only the written `...` / `*` tells it apart
    # from a call with a path alone.
    it "answers Dynamic[top] for a forwarded or splatted argument list" do
      expect(dumped(<<~RUBY)).to eq([unread] * 3)
        def a(...) = dump_type(CSV.read(...))                     # either
        def b(path, **) = dump_type(CSV.read(path, **))           # either
        def c(*args) = dump_type(CSV.read(*args))                 # either
      RUBY
    end

    it "reports nothing on the ordinary Table and Row calls" do
      expect(reports(<<~RUBY)).to eq([])
        def f(path, src)
          t = CSV.read(path, headers: true)
          t.headers.map(&:to_sym)                             # [:a, :b]
          t.map { |row| row["a"].to_i }                       # [1, 3]
          t.each { |row| row["a"].strip }                     # "1", "3"
          t.by_col[0]                                         # ["1", "3"]
          CSV.parse(src, headers: true).first.to_h            # {"a" => "1", "b" => "2"}
          CSV.readlines(path, headers: true).headers          # ["a", "b"]
          CSV.parse_line("1,2", headers: %w[x y])["x"]        # "1"
          r = CSV.parse(src, headers: true) { |row| row.to_h }
          r.inspect                                           # "nil"
        end
      RUBY
    end

    it "reports no return-type mismatch beside a signature that declares the table" do
      sig = { "c.rbs" => "class C\n  def self.table: (String) -> CSV::Table[CSV::Row]\nend\n" }
      source = "class C\n  def self.table(path) = CSV.read(path, headers: true)\nend\n"
      expect(reports(source, sig: sig)).to eq([])
    end

    it "reports nothing on a forwarding wrapper's caller" do
      expect(reports(<<~RUBY)).to eq([])
        def load(...) = CSV.read(...)
        def g(path) = load(path, headers: true).headers           # ["a", "b"]
      RUBY
    end

    # The hash another method turns off stays unread, so `flatten` on the Array Ruby answers is not reported.
    it "does not read headers from the typed shape of a hash another method mutates" do
      expect(reports(<<~RUBY)).to eq([])
        OPTS = { headers: true }
        def plain! = OPTS[:headers] = false
        def f(path)
          plain!
          CSV.read(path, **OPTS).flatten                          # ["a", "b", "1", "2", "3", "4"]
        end
      RUBY
    end
  end

  # A concrete table type types a row's fields as rbs does, `String`, and reports on every program below (#4341).
  describe "nothing is reported on what a concrete table type would mistype" do
    it "stays silent on fields and headers that converters change" do
      expect(reports(<<~'RUBY')).to eq([])
        def f(src)
          CSV.parse(src, headers: true, converters: :numeric).each do |row|
            row.each { |name, value| puts "#{name}: #{value.round(1)}" }   # "a: 1", "b: 2"
            row.select { |_h, v| v.even? }                                  # [["b", 2]]
            row.max_by { |_h, v| v.abs }                                    # ["b", 2]
          end
          CSV.parse(src, headers: true, header_converters: :symbol).each do |row|
            row.each { |h, _| h.to_proc }                                   # Proc, Proc
          end
          CSV.parse(src, headers: true, converters: ->(v) { v.to_i }).each do |row|
            row.each_pair { |_h, v| v.succ }                                # 2, 3
          end
          CSV.parse_line("1,2", headers: %w[a b], converters: :integer).map { |_h, v| v.round(1) }  # [1, 2]
        end
      RUBY
    end

    it "stays silent on a block that destructures a row" do
      expect(reports(<<~RUBY)).to eq([])
        def f(src)
          t = CSV.parse(src, headers: true)
          t.each { |x, y| x.last }                  # x is ["a", "1"]: "1"
          t.map { |x, y| [x.first, y.class] }       # [["a", Array]]
          t.each { |x, *rest| x.last }              # "1"
        end
      RUBY
    end

    it "stays silent on a table read by column" do
      expect(reports(<<~RUBY)).to eq([])
        def f(src)
          table = CSV.parse(src, headers: true)
          table.by_col!
          table.each { |column| column.last }       # ["1"], ["2"]
        end
      RUBY
    end

    # A project's own method is answered by the override (#4340); Ruby prints "a-b", "p" and "X".
    it "stays silent on a project's own CSV methods called with headers" do
      expect(reports(<<~RUBY).map(&:first) - ["def.return-type-mismatch"]).to eq([])
        class CSV
          def self.parse(src, headers: false) = src.split(",")
          def self.read(path, headers: false) = [path]
          def self.parse_line(line, headers: false) = line.upcase
        end
        def f
          CSV.parse("a,b", headers: true).join("-").upcase        # "A-B"
          CSV.read("p", headers: true).first.upcase               # "P"
          CSV.parse_line("x", headers: true).downcase             # "x"
        end
      RUBY
    end

    it "stays silent on an instance variable that holds an Array and then a table" do
      expect(reports(<<~RUBY)).to eq([])
        class Store
          def initialize
            @rows = []
          end

          def load(src)
            @rows = CSV.parse(src, headers: true)
            @rows.map(&:to_h)                       # [{"a" => "1", "b" => "2"}]
          end
        end
        class Store2
          def initialize(src)
            @rows = CSV.parse(src, headers: true)
          end

          def reset
            @rows = []
            @rows.map(&:to_h)                       # []
          end
        end
      RUBY
    end

    # Known limit (#4341): master reported these two on the wrong type.
    it "does not report a misspelt method or flatten on the result of a headers call" do
      expect(reports(<<~RUBY)).to eq([])
        def f(path)
          CSV.read(path, headers: true).no_such_method            # NoMethodError
          CSV.read(path, headers: true).flatten                   # NoMethodError
        end
      RUBY
    end
  end

  # A count or an index from a headers result is untyped. A use of a slice from 0 with such a length is not reported
  # where the slice is written to a local or used at once (#4367); copied, joined, rewritten, tested or returned it
  # still is (#4392, #4388). Ruby prints ["ID", "NAME"] twice and "ID".
  it "reports nothing on a slice sized by a headers result" do
    expect(reports(<<~RUBY)).to eq([])
      COLS = "id,name,mail".split(",")
      def f(src)
        rows = CSV.parse(src, headers: true)
        used = COLS[0, rows.size]
        used.map(&:upcase)                                      # ["ID", "NAME"]
        last = 0
        rows.each_with_index { |_row, i| last = i }
        COLS[0, last + 1].map(&:upcase)                         # ["ID", "NAME"]
        COLS[0, [rows.size, 1].min].map(&:upcase)               # ["ID"]
      end
    RUBY
  end

  describe "CSV::Row's conversions (no rbs line declares them)" do
    it "reports nothing on to_ary, deconstruct and deconstruct_keys of a row the program builds" do
      expect(reports(<<~RUBY)).to eq([])
        def f
          row = CSV::Row.new(%w[a], %w[1])
          row.to_ary.size                                         # 1
          row.deconstruct.size                                    # 1
          row.deconstruct_keys(nil).keys                          # [:a]
        end
      RUBY
    end

    it "still reports a method CSV::Row does not have" do
      expect(reports(<<~RUBY).map(&:first)).to eq(["call.undefined-method"])
        def f
          CSV::Row.new(%w[a], %w[1]).no_such_method
        end
      RUBY
    end

    # A project that declares one itself keeps its own, and CSV::Row stays typed: no definition-build failure.
    it "lets a project signature of CSV::Row#to_ary stand" do
      sig = { "row.rbs" => "class CSV\n  class Row\n    def to_ary: () -> Integer\n  end\nend\n" }
      source = <<~RUBY
        def f
          row = CSV::Row.new(%w[a], %w[1])
          dump_type(row.to_ary)
          row.no_such_method
        end
      RUBY
      result = analyzed(source, sig: sig)
      summary = result.diagnostics.reject { |d| d.qualified_rule == "call.unresolved-toplevel" }.filter_map do |d|
        d.message.start_with?("dump_type") ? d.message.delete_prefix("dump_type: ") : d.qualified_rule
      end
      expect(summary).to eq(%w[Integer call.undefined-method])
    end
  end

  describe "left as they were" do
    # The block parameter comes from upstream rbs through the block probe, not from this tier. Ruby: "1".
    it "still reports on the block parameter of parse with headers" do
      expect(reports(<<~RUBY).map(&:first)).to eq(["call.argument-type-mismatch"])
        def f(src)
          CSV.parse(src, headers: true) { |row| row["a"] }
        end
      RUBY
    end

    # rbs declares `CSV#read: () -> Array[Array[String?]]`. Ruby: ["a", "b"].
    it "still reports on CSV#read of an instance opened with headers" do
      expect(reports(<<~RUBY).map(&:first)).to eq(["call.undefined-method"])
        def f(src)
          CSV.new(src, headers: true).read.headers
        end
      RUBY
    end

    it "stays silent on a nil check of parse_line" do
      expect(reports(<<~RUBY)).to eq([])
        def f(line)
          row = CSV.parse_line(line)
          return if row.nil?

          row.first
        end
      RUBY
    end
  end
end
