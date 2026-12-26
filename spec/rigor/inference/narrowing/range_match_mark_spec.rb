# frozen_string_literal: true

require "spec_helper"

# Issue #4375 — a `when` or `===` on a Range with a number endpoint reads a value Rigor knew nothing about as `Numeric`,
# which the program never wrote. The binding stays `Numeric` and the local is marked, so the call rules do not judge
# `n.times` or `n.to_s(16)` against it. Every silent program runs in Ruby with a number that matches.
RSpec.describe "Rigor::Inference::Narrowing on a number Range" do
  def diagnostics(source, signature_paths: nil)
    settings = { "paths" => [], "signature_paths" => signature_paths }.compact
    runner = Rigor::Analysis::Runner.new(configuration: Rigor::Configuration.new(settings), cache_store: nil)
    result = guarded_run_source(runner, source: source, path: "mem.rb")
    result.diagnostics.select { |d| d.path == "mem.rb" }.map(&:message)
  end

  # The reports on `def t(o, c)` with `body`.
  def reported(body) = diagnostics("def t(o, c)\n#{body}\nend\n")

  describe "a call on the Numeric reading of an untyped value" do
    {
      "a `when` with an Integer range" => "case o\nwhen 1..9 then o.times.to_a\nend",
      "a `when` with a Float range" => "case o\nwhen 1.0..3.0 then o.nan?\nend",
      "a `when` with an endless range" => "case o\nwhen 1.. then o.pred\nend",
      "a `when` with a beginless range" => "case o\nwhen ..9 then o.succ\nend",
      "a `===` on a parenthesised range" => "(1..3) === o ? o.even? : false",
      "the code past a `return unless`" => "return unless (1..3) === o\no.digits",
      "a union with an untyped part" => %(n = c ? "s" : o\ncase n\nwhen 1..9 then n.times\nend),
      "a later guard on the local" => "case o\nwhen 1..9 then o.times if o\nend",
      "a guard that takes the `nil` out" => "case o\nwhen 1..9, nil then o.succ if o\nend",
      "an inner Range clause and its `else`" =>
        "case o\nwhen 1..3\ncase o\nwhen 2..3 then o.even?\nelse o.succ\nend\nend",
      "a block that does not write the local" => "case o\nwhen 1..9 then [1].map { o.succ }\nend",
      "a receiver in parentheses" => "case o\nwhen 1..9 then (o).even?\nend",
      "an arity only the matched class takes" => "case o\nwhen 0..255 then o.to_s(16)\nend",
      "an argument `Numeric` declares narrower" => %(case o\nwhen 1..9 then o.coerce("2")\nend)
    }.each do |label, body|
      it "is not reported under #{label}" do
        expect(reported(body)).to eq([])
      end
    end

    it "is not reported for a method the project gives a number class" do
      source = "class Float\n  def half = self / 2\nend\ndef a(o)\n  case o\n  when 1.0..9.0 then o.half\n  end\nend\n"

      expect(diagnostics(source)).to eq([])
    end

    it "is not reported on a value declared `top`" do
      sig = RunnerHelpers.materialise_sig("a.rbs" => "class Object\n  def topper: () -> top\nend\n")
      source = "def a\n  n = topper\n  case n\n  when 1..9 then n.times\n  end\nend\n"

      expect(diagnostics(source, signature_paths: [sig])).to eq([])
    end

    it "keeps the `Numeric` binding, so nothing else reads the value differently" do
      source = "def a(o)\n  case o\n  when 1..9 then o.no_such_method if o.is_a?(Integer)\n  end\nend\n"

      expect(diagnostics(source)).to contain_exactly(a_string_including("`no_such_method' for Integer"))
    end
  end

  describe "a report that stays" do
    {
      "a method no number has" => ["case o\nwhen 1..9 then o.upcase\nend", "`upcase' for Numeric"],
      "a misspelled method" => ["case o\nwhen 1..9 then o.lenght\nend", "`lenght' for Numeric"],
      "an arity on a known subject" => ["n = Object.new\ncase n\nwhen 1..9 then n.to_s(16)\nend", "wrong number"],
      "a known subject a Range narrows to `Numeric`" =>
        ["n = Object.new\ncase n\nwhen 1..9 then n.times\nend", "`times' for Numeric"],
      "`when Numeric`, which the program wrote" => ["case o\nwhen Numeric then o.times\nend", "`times' for Numeric"],
      "a String range" => [%(case o\nwhen "a".."m" then o.times\nend), "`times' for String"],
      "a local written past the match" => [%(case o\nwhen 1..9\no = "s"\no.times\nend), %(`times' for "s")]
    }.each do |label, (body, message)|
      it "is made for #{label}" do
        expect(reported(body)).to include(a_string_including(message))
      end
    end
  end
end
