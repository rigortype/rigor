# frozen_string_literal: true

require "spec_helper"

# Issue #4367 — a local written from a slice from 0 whose length has an unknown type keeps its `E | nil` type, and only
# `call.possible-nil-receiver` declines on it. The length here is an untyped parameter, `JSON.parse(src).size` or an
# untyped method's result. The Ruby values below are for a length of 2; with `n = -1` each slice is nil.
RSpec.describe "a slice from 0 with a length of unknown type", type: :runner do
  def reports(source, sig: {}, config: {}, files: {})
    result = analyze(source, sig: sig, config: config, files: files)
    result.diagnostics.reject { |d| d.severity == :info }.map { |d| [d.qualified_rule, d.line] }
  end

  let(:head) do
    <<~RUBY
      require "json"
      COLS = "id,name,mail".split(",")
      STR = ENV.fetch("NOPE", "id,name")
      TUP = ["id", "name"]
      def size_of(x) = x.size
    RUBY
  end

  def possible_nil(line) = ["call.possible-nil-receiver", line]

  it "reports nothing on a use of the local, for an Array, a String, a literal and a refined String and a tuple" do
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
        d = File.dirname(src)[0, rows.size]
        d.upcase
        t = TUP[0, rows.size - 1]
        t.map(&:upcase)                             # ["ID"]
        m = COLS[0, [rows.size, 3].min]
        m.map(&:upcase)                             # ["ID", "NAME"]
        p = (COLS[0, rows.size])
        p.size                                      # 2
        c = src ? COLS[0, rows.size] : []
        c.size                                      # 2
      end
    RUBY
  end

  # The type keeps its `nil`, so every guard reads as it did without the mark.
  it "reports nothing on a second guard of the local" do
    expect(reports("#{head}#{<<~RUBY}")).to eq([])
      def twice(n)
        y = COLS[0, n]
        return 0 unless y
        k = 1 if y
        k + 1                                       # 2
      end

      def two_arms(n)
        y = COLS[0, n]
        w = case y
            when nil then 0
            when Array then 1
            end
        w + 1                                       # 2
      end

      def narrowed(n)
        y = STR[0, n]
        y.no_such_method if y.is_a?(Integer)
        y.upcase if y.is_a?(String)                 # "ID"
      end
    RUBY
  end

  it "still reports where the length may be negative or is no Integer" do
    expect(reports("#{head}#{<<~RUBY}")).to eq([possible_nil(8), possible_nil(13), possible_nil(18)])
      def f(n)
        y = COLS[0, gets.to_i]
        y.size
      end

      def g(n)
        y = COLS[0, n || -1]
        y.size
      end

      def h(n)
        y = COLS[0, n ? n.size : nil]
        y.size
      end
    RUBY
  end

  it "still reports from an unknown start and on the program's own nil" do
    expect(reports("#{head}#{<<~RUBY}")).to eq([possible_nil(8), possible_nil(13)])
      def f(n)
        y = COLS[n, 1]
        y.size
      end

      def g(n, c)
        y = c ? COLS[0, n] : nil
        y.size
      end
    RUBY
  end

  it "still reports where the project defines the read" do
    source = <<~RUBY
      class Array
        def [](*) = nil
      end

      def f(n)
        y = %w[a b].dup[0, n]
        y.size
      end
    RUBY
    expect(reports(source)).to include(possible_nil(7))
  end

  it "still reports where a pre_eval: reopen defines the read" do
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "patch.rb"), "class String\n  def slice(*) = nil\nend\n")
      source = "def f(s, n)\n  y = ENV.fetch(\"A\").slice(0, n)\n  y.size\nend\n"
      expect(reports(source, config: { "pre_eval" => [File.join(dir, "patch.rb")] })).to eq([possible_nil(3)])
    end
  end

  # Known limit: only the local is marked, so a declared return and a use with no local read as before.
  it "still reports a declared return" do
    sig = { "c.rbs" => "class C\n  def a: (untyped) -> Array[String]\nend\n" }
    expect(reports("class C\n  def a(n) = %w[a b][0, n]\nend\n", sig: sig).map(&:first))
      .to eq(["def.return-type-mismatch"])
  end
end
