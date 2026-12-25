# frozen_string_literal: true

require "spec_helper"

# Issue #4307 — `CSV.read` / `readlines` / `parse` / `parse_line` answer a `CSV::Table` / `CSV::Row` when `headers:`
# turns headers on. The rule is "Bundled CSV returns" in `docs/type-specification/rbs-extended.md`. Every Ruby value
# below is what csv 3.3.5 answers under Ruby 4.0 for a file `a,b\n1,2\n3,4\n` (`path`) and `src = "a,b\n1,2\n"`.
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

  def table = "CSV::Table[CSV::Row]"
  def array = "Array[Array[String?]]"
  def either = "Dynamic[#{array} | #{table}]"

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
  end

  # The other overrides in the same table are not CSV calls, whatever their second argument is.
  it "does not read the options of an override that is not CSV's" do
    expect(dumped(<<~RUBY).join).not_to include("CSV")
      require "json"
      def f(src) = dump_type(JSON.load(src, nil))                 # Object
    RUBY
  end

  describe "on: the headers are written at the call" do
    it "answers CSV::Table for a literal headers value on read, readlines and parse" do
      expect(dumped(<<~RUBY)).to eq([table] * 8)
        def f(path, src)
          dump_type(CSV.read(path, headers: true))                # CSV::Table
          dump_type(CSV.read(path, headers: true, col_sep: ";"))  # CSV::Table
          dump_type(CSV.read(path, headers: %w[a b]))             # CSV::Table
          dump_type(CSV.read(path, headers: :first_row))          # CSV::Table
          dump_type(CSV.read(path, headers: "a,b"))               # CSV::Table
          dump_type(CSV.readlines(path, headers: true))           # CSV::Table
          dump_type(::CSV.parse(src, headers: true))              # CSV::Table
          dump_type(CSV.read(path, headers: true) { })            # CSV::Table
        end
      RUBY
    end

    # `parse_line` with `headers: true` on one line answers nil in Ruby; with an Array of headers it answers a Row.
    # The answer is the non-nil CSV::Row, mirroring the non-nil Array row.
    it "answers a non-nil CSV::Row for parse_line" do
      expect(dumped(<<~RUBY)).to eq(%w[CSV::Row])
        def f
          dump_type(CSV.parse_line("1,2", headers: %w[x y]))      # CSV::Row
        end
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
        end
      RUBY
    end

    it "reports no return-type mismatch beside a signature that declares the table" do
      sig = { "c.rbs" => "class C\n  def self.table: (String) -> CSV::Table[CSV::Row]\nend\n" }
      source = "class C\n  def self.table(path) = CSV.read(path, headers: true)\nend\n"
      expect(reports(source, sig: sig)).to eq([])
    end

    # The third call raises NoMethodError in Ruby (`Table` has no `flatten`), which master accepted as an Array call.
    it "still reports what neither Array nor CSV::Table answers, and flatten on a table" do
      expect(reports(<<~RUBY)).to eq(
        def f(path)
          CSV.read(path).no_such_method
          CSV.read(path, headers: true).no_such_method
          CSV.read(path, headers: true).flatten
        end
      RUBY
        [["call.undefined-method", "undefined method `no_such_method' for #{array}"],
         ["call.undefined-method", "undefined method `no_such_method' for #{table}"],
         ["call.undefined-method", "undefined method `flatten' for #{table}"]]
      )
    end
  end

  describe "unknown: a Dynamic of both shapes" do
    it "answers Dynamic where the value of headers is not written as a literal" do
      expect(dumped(<<~RUBY)).to eq(([either] * 3) + ["Dynamic[Array[String?] | CSV::Row]"])
        HDR = %w[a b].freeze
        def f(path, flag)
          dump_type(CSV.read(path, headers: flag))                # either
          dump_type(CSV.read(path, headers: HDR))                 # CSV::Table
          opts = { headers: true }
          dump_type(CSV.read(path, **opts))                       # CSV::Table
          dump_type(CSV.parse_line("1,2", headers: flag))         # either
        end
      RUBY
    end

    # A later `**` or a repeated key overrides the literal in Ruby, so only a keyword list that writes one `headers:`
    # and no `**` is read as `on`.
    it "answers Dynamic where the written keyword list can override its headers literal" do
      expect(dumped(<<~RUBY)).to eq([either, either])
        NO_HEADERS = { headers: false }.freeze
        def f(path, flag)
          dump_type(CSV.read(path, headers: true, **NO_HEADERS))  # Array
          dump_type(CSV.read(path, headers: true, headers: flag)) # either
        end
      RUBY
    end

    # Braced or String-keyed options and a second positional raise ArgumentError in Ruby; none is read as `on` or
    # `off`.
    it "answers Dynamic for a braced hash, a String key and a second positional" do
      expect(dumped(<<~RUBY)).to eq([either] * 4)
        def f(path)
          dump_type(CSV.read(path, { headers: true }))            # ArgumentError
          dump_type(CSV.read(path, "headers" => true))            # ArgumentError
          dump_type(CSV.read(path, "r"))                          # ArgumentError
          dump_type(CSV.read(path, "r", col_sep: ";"))            # ArgumentError
        end
      RUBY
    end

    # `parse` with a block answers nil in Ruby whatever the headers say.
    it "answers Dynamic for parse with headers and a block" do
      expect(dumped(<<~RUBY)).to eq([either, either])
        def f(src)
          dump_type(CSV.parse(src, headers: true) { |row| row })  # NilClass
          dump_type(CSV.parse(src, headers: true, &:to_h))        # NilClass
        end
      RUBY
    end

    it "answers Dynamic where the call is not written under its own name" do
      expect(dumped(<<~RUBY)).to eq([either, either])
        def f(path)
          dump_type(CSV.send(:read, path, headers: true))         # CSV::Table
          dump_type(CSV.method(:read).call(path, headers: true))  # CSV::Table
        end
      RUBY
    end

    # A forwarded call reaches the tier as one `Dynamic` argument, so only the written `...` / `*` tells it apart
    # from a call with a path alone.
    it "answers Dynamic for a forwarded or splatted argument list" do
      expect(dumped(<<~RUBY)).to eq([either] * 3)
        def a(...) = dump_type(CSV.read(...))                     # either
        def b(path, **) = dump_type(CSV.read(path, **))           # either
        def c(*args) = dump_type(CSV.read(*args))                 # either
      RUBY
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

  describe "CSV::Row's conversions (no rbs line declares them)" do
    it "reports nothing on to_ary, deconstruct and deconstruct_keys" do
      expect(reports(<<~RUBY)).to eq([])
        def f(path)
          CSV.read(path, headers: true).each do |row|
            row.to_ary.size                                       # 2
            row.deconstruct.size                                  # 2
            row.deconstruct_keys(nil).keys
          end
        end
      RUBY
    end

    it "still reports a method CSV::Row does not have" do
      expect(reports(<<~RUBY).map(&:first)).to eq(["call.undefined-method"])
        def f
          CSV.parse_line("1,2", headers: %w[x y]).no_such_method
        end
      RUBY
    end

    # A project that declares one itself keeps its own, and CSV::Row stays typed: no definition-build failure.
    it "lets a project signature of CSV::Row#to_ary stand" do
      sig = { "row.rbs" => "class CSV\n  class Row\n    def to_ary: () -> Integer\n  end\nend\n" }
      source = <<~RUBY
        def f
          dump_type(CSV.parse_line("1,2", headers: %w[x y]).to_ary)
          CSV.parse_line("1,2", headers: %w[x y]).no_such_method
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
