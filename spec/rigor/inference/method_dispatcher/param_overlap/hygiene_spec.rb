# frozen_string_literal: true

require "spec_helper"
require "prism"

# ADR-140 WD1 (#3790): `ParamOverlap`, and the walk over it (`OverloadReach`, slice S2), decide by the RBS hierarchy
# and the carriers, never by a list of class names. Outside the oracle's three tables, the only class name the files may
# spell is one in {ALLOWED}, and each of those must still occur.
module ParamOverlapHygiene
  DIRECTORY = File.expand_path("../../../../../lib/rigor/inference/method_dispatcher", __dir__)
  PATH = File.join(DIRECTORY, "param_overlap.rb")
  WALK = [File.join(DIRECTORY, "overload_reach.rb"), *Dir[File.join(DIRECTORY, "overload_reach", "*.rb")]].freeze
  TABLES = %i[PARAMETER_ROWS NOT_PARAMETER_NODES ARGUMENT_ROWS].freeze
  ALLOWED = {
    "Class" => "an instance is no class object, and a class object is an instance of Class; neither is sayable " \
               "without naming it, and `Class.name` would only hide the spelling"
  }.freeze
end

RSpec.describe "ParamOverlap hygiene" do
  let(:path) { ParamOverlapHygiene::PATH }
  let(:tables) { ParamOverlapHygiene::TABLES }
  let(:allowed) { ParamOverlapHygiene::ALLOWED }

  let(:spelled) { spelled_in(path) }

  def spelled_in(path)
    found = []
    walk = lambda do |node|
      next if node.is_a?(Prism::ConstantWriteNode) && tables.include?(node.name)

      found << node.unescaped if node.is_a?(Prism::StringNode) || node.is_a?(Prism::SymbolNode)
      node.compact_child_nodes.each { |child| walk.call(child) }
    end
    walk.call(Prism.parse_file(path).value)
    found.grep(/\A(::)?[A-Z]\w*(::[A-Z]\w*)*\z/)
  end

  it "reads the walk's files" do
    expect(ParamOverlapHygiene::WALK.map { |file| File.basename(file, ".rb") }).to contain_exactly(
      "overload_reach", "argument_lists", "arms", "call_shape", "coverage", "pinned_parameter", "priors", "reached"
    )
  end

  it "spells no class name in the walk's files" do
    expect(ParamOverlapHygiene::WALK.flat_map { |file| spelled_in(file) }).to eq([])
  end

  it "reads the tables it exempts" do
    source = File.read(path)
    tables.each { |name| expect(source).to include("#{name} = {") }
  end

  it "spells no class name outside the tables but the allowed ones" do
    expect(spelled.uniq - allowed.keys).to eq([])
  end

  it "still spells every allowed name, each with a reason" do
    expect(allowed.keys - spelled).to eq([])
    expect(allowed.values).to all(match(/\S{3}/))
  end
end
