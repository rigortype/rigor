# frozen_string_literal: true

require "spec_helper"

# Issue #4367 — a slice from 0 whose length has an unknown type answers `Dynamic[top]`, so nothing is said about it.
# The length here is an untyped parameter, `JSON.parse(src).size` or an untyped method's result. The Ruby values
# below are for a length of 2 (`[1, 2]`, `"[1,2]"`, `:ab`); with `n = -1` each slice is nil.
RSpec.describe "a slice from 0 with a length of unknown type", type: :runner do
  def reports(source, sig: {})
    analyze(source, sig: sig).diagnostics.reject { |d| d.severity == :info }.map { |d| [d.qualified_rule, d.line] }
  end

  let(:head) do
    <<~RUBY
      require "json"
      COLS = "id,name,mail".split(",")
      STR = "id,name"
      TUP = ["id", "name"]
      def size_of(x) = x.size
    RUBY
  end

  it "reports nothing on a use of the slice of an Array, a String, a literal String or a tuple" do
    expect(reports("#{head}#{<<~RUBY}")).to eq([])
      def f(rows, src)
        y = COLS[0, rows.size]
        y.map(&:upcase)                             # ["ID", "NAME"]
        z = COLS.slice(0, JSON.parse(src).size)
        z.map(&:upcase)                             # ["ID", "NAME"]
        s = STR[0, size_of(rows)]
        s.upcase                                    # "ID"
        l = "id,name".slice(0, rows.size)
        l.upcase                                    # "ID"
        t = TUP[0, rows.size - 1]
        t.map(&:upcase)                             # ["ID"]
        m = COLS[0, [rows.size, 3].min]
        m.map(&:upcase)                             # ["ID", "NAME"]
        again = y[0, 1]
        again.size                                  # 1
      end
    RUBY
  end

  # The slice may be nil, so a guard on it is not dead and neither arm of one is reported.
  it "reports nothing on a guard of the slice" do
    expect(reports("#{head}#{<<~RUBY}")).to eq([])
      def takes(v) = v
      class Holder
        def initialize(n)
          @y = COLS[0, n]
          @y = STR[0, n]
        end

        def guards(n)
          y = COLS[0, n]
          return :neg unless y
          return :neg if y.nil?

          z = y || []
          y ||= []
          y.each { |e| e.upcase }
          case STR[0, n]
          when nil then :neg
          else [z, y&.size, takes(COLS[0, n])]
          end
        end
      end
    RUBY
  end

  it "reports no return mismatch beside a signature that declares the slice" do
    sig = { "c.rbs" => "class C\n  def a: (untyped) -> Array[String]\n  def s: (untyped) -> String\nend\n" }
    source = "class C\n  def a(n) = %w[a b][0, n]\n  def s(n) = \"ab\".slice(0, n)\nend\n"
    expect(reports(source, sig: sig)).to eq([])
  end

  it "still reports on a length typed Integer that may be negative" do
    expect(reports("#{head}y = COLS[0, gets.to_i]\ny.size\n")).to eq([["call.possible-nil-receiver", 7]])
  end
end
