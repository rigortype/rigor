# frozen_string_literal: true

require "spec_helper"
require "prism"
require "tmpdir"

# Issue #4165 — `a && b` is `a` only when `a` is falsey, so a left value that is always truthy is never the
# result. Witness: `Data.define(:v).new(nil) && :x`, `Struct.new(:v).new(nil) && :x`, `rand(1..5) && :x`,
# `rand(1.0..5.0) && :x`, `Data.define && :x` and `Struct.new(:v) && :x` answer `:x`.
RSpec.describe "always-truthy carriers on a falsey edge" do
  def type_of_last(source)
    environment = Rigor::Environment.default
    program = Prism.parse(source).value
    program.statements.body.reduce([nil, Rigor::Scope.empty(environment: environment)]) do |(_, scope), statement|
      scope.evaluate(statement)
    end.first.describe(:short)
  end

  {
    "Data instance" => "Data.define(:v).new(1)",
    "Struct instance" => "Struct.new(:v).new(1)",
    "Integer range" => "rand(1..5)",
    "Float range" => "rand(1.0..5.0)",
    "Data class object" => "Data.define(:v)",
    "Struct class object" => "Struct.new(:v)"
  }.each do |carrier, value|
    it "drops a #{carrier} from the value of `&&`" do
      expect(type_of_last("h = (#{value} if rand < 0.5)\nh && :x\n")).to eq(":x?")
    end
  end

  it "drops a Data instance from the falsey arm of a conditional" do
    expect(type_of_last("h = (Data.define(:v).new(1) if rand < 0.5)\nh ? 1 : h\n")).to eq("1?")
  end

  it "reads only nil after a `return x if x` guard over a Data instance or nil" do
    source = <<~RUBY
      x = (Data.define(:v).new(1) if rand < 0.5)
      return x if x
      x
    RUBY

    expect(type_of_last(source)).to eq("nil")
  end

  it "drops an Integer range from the falsey arm of a conditional" do
    expect(type_of_last("h = (rand(1..5) if rand < 0.5)\nh ? :x : h\n")).to eq(":x?")
  end

  it "reads only nil after a `return x if x` guard over an Integer range or nil" do
    expect(type_of_last("x = (rand(1..5) if rand < 0.5)\nreturn x if x\nx\n")).to eq("nil")
  end

  # Witness: a class with its own `method(name)` may answer `nil` for `recv.method(:show)` (#4263), e.g.
  # `def method(name) = { index: -> {} }[name]`, so `router.method(:show) && true` is `nil`.
  it "keeps a bound method in the value of `&&`" do
    source = <<~RUBY
      router = Class.new { def method(name) = { index: -> { 1 } }[name] }.new
      handler = router.method(:show)
      handler && :x
    RUBY

    expect(type_of_last(source)).to include("#show")
  end

  def falsey_local(source, name, environment: Rigor::Environment.default)
    program = Prism.parse(source).value
    *seed, conditional = program.statements.body
    scope = seed.reduce(Rigor::Scope.empty(environment: environment)) do |acc, statement|
      acc.evaluate(statement).last
    end
    Rigor::Inference::Narrowing.predicate_scopes(conditional.predicate, scope).last.local(name).describe(:short)
  end

  # `nil&.positive?` is `nil`, so a skipped call takes the falsey edge and `x` can still be `nil` there. Witness:
  # `x = nil; x&.positive?` is `nil`, and so are `negative?`, `nonzero?`, `>`, `>=`, `<`, `<=`, `!`, `nil?`,
  # `instance_of?(NilClass)` and `==(nil)` called with `&.`.
  {
    "&.positive?" => "Integer[-5..0]?",
    "&.negative?" => "Integer[0..5]?",
    "&.nonzero?" => "0?",
    "&.>(0)" => "Integer[-5..0]?",
    "&.>=(0)" => "Integer[-5..-1]?",
    "&.<(0)" => "Integer[0..5]?",
    "&.<=(0)" => "Integer[1..5]?",
    "&.!" => "Integer[-5..5]?",
    "&.nil?" => "Integer[-5..5]?",
    "&.instance_of?(NilClass)" => "Integer[-5..5]?",
    "&.==(nil)" => "Integer[-5..5]?"
  }.each do |call, expected|
    it "keeps `nil` on the falsey edge of `x#{call}`" do
      source = "x = (rand(-5..5) if rand < 0.5)\nif x#{call} then 1 end\n"

      expect(falsey_local(source, :x)).to eq(expected)
    end
  end

  it "keeps the `elsif x` arm of a safe-navigation predicate reachable" do
    source = <<~RUBY
      x = (rand(-5..5) if rand < 0.5)
      if x&.positive? then :pos elsif x then :nonpos else :none end
    RUBY

    expect(type_of_last(source).split(" | ")).to contain_exactly(":none", ":nonpos", ":pos")
  end

  it "keeps `nil` on the falsey edge of a safe-navigation predicate over a Float" do
    source = "y = (rand(1.0..5.0) if rand < 0.5)\nif y&.positive? then 1 end\n"

    expect(falsey_local(source, :y)).to eq("Float[1.0..5.0]?")
  end

  it "keeps `nil` on the falsey edge of a `predicate-if-false` safe-navigation call" do
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "box.rbs"), <<~RBS)
        class Box
          %a{rigor:v1:predicate-if-false self is ~nil} def ready?: () -> bool
        end
      RBS
      environment = Rigor::Environment.for_project(signature_paths: [dir])
      source = "b = (Box.new if rand < 0.5)\nif b&.ready? then 1 end\n"

      expect(falsey_local(source, :b, environment: environment)).to eq("Box?")
    end
  end
end
