# frozen_string_literal: true

require "spec_helper"

# Issue #4528 — the several-overload path of `call.argument-type-mismatch` judges an argument typed `Object` as the
# one-overload path does, so the overload count does not change the answer.
RSpec.describe "Object argument-type-mismatch (#4528)" do
  include RunnerHelpers

  let(:rbs) do
    <<~RBS
      interface _Closer
        def close_it: () -> void
      end

      type kstr = String

      class H
        def obj: () -> Object
        def basic: () -> BasicObject
        def arr: () -> Array[Object]
        def two: (path) -> Integer | (path, Integer) -> String
        def one: (path) -> Integer
        def stwo: (String) -> Integer | (String, Integer) -> String
        def sone: (String) -> Integer
        def itwo: (_Closer) -> Integer | (_Closer, Integer) -> String
        def ione: (_Closer) -> Integer
        def ktwo: (kstr) -> Integer | (kstr, Integer) -> String
        def kone: (kstr) -> Integer
        def pair: (path, String) -> Integer | (path, String, Integer) -> String
        def mixed: (String) -> Integer | (path, Integer) -> String
        def atwo: (Array[String]) -> Integer | (Array[String], Integer) -> String
      end
    RBS
  end

  def reported(line)
    analyze(files: { "code.rb" => "h = H.new\n#{line}\n" }, sig: { "h.rbs" => rbs })
      .diagnostics.select { |d| d.rule == "call.argument-type-mismatch" }.map(&:message)
  end

  it "is silent on both paths for a parameter that holds an interface" do
    %w[one two].each do |name|
      expect(reported("h.#{name}(h.obj)")).to be_empty
      expect(reported("h.#{name}(Object.new)")).to be_empty
      expect(reported("h.#{name}(h.obj) { }")).to be_empty
    end
  end

  it "is silent when any one overload's parameter does not refuse it" do
    expect(reported("h.mixed(h.obj)")).to be_empty
  end

  it "is silent for library methods whose overloads take `path` or `string`" do
    ["File.read(h.obj)", '"a".tr(h.obj, "b")', '"a".sub(h.obj, "b")', "IO.readlines(h.obj)"].each do |line|
      expect(reported(line)).to be_empty
    end
  end

  it "reports on both paths what the one-overload path reports" do
    %w[sone stwo ione itwo kone ktwo].each do |name|
      expect(reported("h.#{name}(h.obj)")).to include(a_string_matching(/got Object/)), name
    end
  end

  it "still reports a wrong argument after an admitted Object" do
    expect(reported("h.pair(h.obj, 1)")).to contain_exactly(a_string_matching(/expected String, got 1/))
  end

  it "still reports what every overload refuses" do
    expect(reported("h.two(1)")).to include(a_string_matching(/got 1/))
    expect(reported("h.two(nil)")).to include(a_string_matching(/got nil/))
    expect(reported("h.two(h.basic)")).to include(a_string_matching(/got BasicObject/))
    expect(reported("h.atwo(h.arr)")).to include(a_string_matching(/got Array\[Object\]/))
  end
end
