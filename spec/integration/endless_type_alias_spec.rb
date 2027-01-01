# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "tmpdir"

require "rigor/analysis/runner"

# Issue #4162 — a call whose signature uses an alias that expands to itself reads `Dynamic[top]`, and the rest of the
# file is checked.
RSpec.describe "a type alias that expands to itself", type: :integration do
  around do |example|
    Dir.mktmpdir("rigor-endless-alias-") { |dir| Dir.chdir(dir) { example.run } }
  end

  let(:aliases) { <<~RBS }
    type spin[T] = spin[T]?
    type a = b
    type b = a?
    type s0 = s0
    type s1 = s1 | Integer
    type s2 = s2 & Integer
    type grows[T] = grows[Array[T]]?
    type o1 = a
    type o2 = Integer | o1
    type o3 = o2
    type json = nil | String | Array[json] | Hash[String, json]
  RBS
  let(:source) { <<~RUBY }
    require "rigor/testing"
    include Rigor::Testing
    c = C.new
    dump_type(c.ret)
    dump_type(c.at)
    dump_type(c.held)
    c.blk { |x| dump_type(x); x }
    c.each { |x| dump_type(x) }
    c.par(nil); c.par(:x); c.par(1.5)
    c.key(k: nil); c.key(k: :x)
    c.over(nil); c.over(:x); c.over("s")
    c.var([1]); c.var(nil); c.var(:x)
    c.bound(1); c.bound(nil)
    c.first
    1.nope
  RUBY

  def signature(type) = <<~RBS
    #{aliases}
    class Holder[T]
      def held: () -> T
    end
    class C < Holder[#{type}]
      include Enumerable[#{type}]
      attr_reader at: #{type}
      def ret: () -> #{type}
      def par: (#{type}) -> Integer
      def key: (k: #{type}) -> Integer
      def over: (#{type}) -> Integer | (String) -> String
      def blk: () { (#{type}) -> #{type} } -> #{type}
      def var: [U] (#{type} | Array[U]) -> U
      def bound: [U < #{type}] (U) -> U
      def each: () { (#{type}) -> void } -> void
    end
  RBS

  def messages(type)
    FileUtils.mkdir_p("sig")
    File.write("sig/a.rbs", signature(type))
    File.write("app.rb", source)
    configuration = Rigor::Configuration.new(
      Rigor::Configuration::DEFAULTS.merge("paths" => %w[app.rb], "signature_paths" => %w[sig])
    )
    guarded_run(Rigor::Analysis::Runner.new(configuration: configuration, cache_store: nil), %w[app.rb])
      .diagnostics.map(&:message)
  end

  %w[spin[Integer] a b s0 s1 s2 grows[Integer] o3].each do |type|
    it "reads `#{type}` as Dynamic[top] in every position and still reports the file's other error" do
      expect(messages(type)).to eq(
        (["dump_type: Dynamic[top]"] * 5) + ["undefined method `nope' for 1"]
      )
    end
  end

  it "keeps the findings of a productive recursive alias" do
    expect(messages("json")).to include(
      a_string_matching(/\Adump_type: .*Array\[.*Hash\[String, /),
      a_string_starting_with("argument type mismatch at `par' on C: expected"),
      "undefined method `nope' for 1"
    )
  end
end
