# frozen_string_literal: true

require "spec_helper"
require_relative "../support/edge_matrix"

# ADR-139 slice E0 (#3789), gate EG3: the edge × storage matrix, pinned at the engine's answers before any slice moves
# them. Each row of spec/fixtures/oracle_rows/edge_matrix.yml is one cell of the cross product of its `edges` and
# `storages` lists: a storage location set to "a", written on the far side of one control-flow edge and read with
# `dump_type` on the near side. Every cell runs under CRuby 4.0 and under the engine (spec/support/edge_matrix.rb),
# and its state is computed, then compared with the pin (H-F0, spec/support/oracle_rows.rb):
#
# - `stale(#N)`: a value Ruby saw at the read is outside the type the engine printed. #N is the issue the edge names
#   for the column: one in #3789's Covers list, one filed from this matrix, or #3789 itself where none narrower
#   does. The slice that fixes it repins.
# - `withheld(rule)`: the type admits every value only through a gradual part, which the named rule put there.
# - `sound`: the type admits every value without one.
#
# The answer itself is pinned too, so a slice that moves a cell without changing its state shows it here.
RSpec.describe "the edge matrix (ADR-139 E0)", type: :runner do
  def engine
    EdgeMatrix.memo[:engine] ||= EdgeMatrix.engine_answers(
      analyze(EdgeMatrix.generated[:program], config: EdgeMatrix::ENGINE_CONFIG).diagnostics
    )
  end

  def answers(row) = engine[EdgeMatrix.generated[:lines].fetch(row["id"])]
  def values(row) = EdgeMatrix.witness[:seen][EdgeMatrix.generated[:lines].fetch(row["id"])]

  def explain(row)
    "row #{row['id']} (#{row['state']})\nengine: #{answers(row).inspect}\nruby: #{values(row).inspect}"
  end

  it "runs every cell under CRuby to the end" do
    witness = EdgeMatrix.witness
    expect(witness[:ok]).to be(true), "#{witness[:stdout]}\n#{witness[:stderr]}"
  end

  EdgeMatrix.rows.each do |row|
    it "#{row['id']} is #{row['state']}" do
      expect(values(row)).not_to be_empty, "Ruby never ran the read: #{explain(row)}"
      expect(answers(row).join(" ; ")).to eq(row.fetch("dump")), explain(row)
      expect(EdgeMatrix.kind(answers(row), values(row))).to eq(row["parsed_state"].kind), explain(row)
    end
  end

  describe "the table" do
    let(:rows) { EdgeMatrix.rows }

    it "holds exactly the cross product of its edges and storages, in order" do
      product = EdgeMatrix.edges.keys.product(EdgeMatrix.storages.keys).map { |pair| EdgeMatrix.cell_id(*pair) }
      expect(rows.map { |row| row["id"] }).to eq(product)
    end

    it "names an edge class of ADR-139, or the control row, for every edge" do
      kinds = EdgeMatrix.edges.values.map { |edge| edge.fetch("kind") }.uniq
      expect(kinds - ["control"] - %w[raise join back exit]).to eq([])
      expect(kinds).to include("control")
    end

    # Each edge says which issue a stale cell of each column cites, so a pin cannot drift to an issue that tracks
    # another mechanism (`while/cvar` pinned to #1464, the global one, fails here).
    it "pins every stale cell to the issue its edge names for its column" do
      wrong = rows.filter_map do |row|
        issue = row["parsed_state"].issue
        next if issue.nil?

        edge, storage = row["id"].split("/")
        map = EdgeMatrix.edges.fetch(edge).fetch("issues", {})
        named = map.fetch(storage, map["*"])
        "#{row['id']} cites ##{issue}; its edge names #{named.inspect}" unless named == issue
      end
      expect(wrong).to eq([])
    end

    # An edge's issues are #3789's Covers, an issue filed from this matrix, or the umbrella itself.
    it "names only issues #3789 covers, filed ones, or #3789" do
      named = EdgeMatrix.edges.values.flat_map { |edge| edge.fetch("issues", {}).values }.uniq
      allowed = EdgeMatrix.harness.fetch("covers") + EdgeMatrix.harness.fetch("filed") + [3789]
      expect(named - allowed).to eq([])
    end

    # The controls must between them answer each column precisely, or a column could pass on an answer no engine
    # could get wrong (a storage the engine always reads as Dynamic).
    it "answers every storage precisely on a control row, and never stale" do
      controls = rows.select { |row| EdgeMatrix.edges.fetch(row["id"].split("/").first)["kind"] == "control" }
      expect(controls.map { |row| row["parsed_state"].kind }).not_to include(:stale)
      precise = controls.select { |row| row["parsed_state"].kind == :sound }.map { |row| row["id"].split("/").last }
      expect(precise.uniq.sort).to eq(EdgeMatrix.storages.keys.sort)
    end

    it "holds a stale, a withheld and a sound cell" do
      expect(rows.map { |row| row["parsed_state"].kind }.uniq.sort).to eq(%i[sound stale withheld])
    end
  end

  describe "a cell's verdict" do
    it "is stale when an answer rejects a value Ruby saw, and withheld when only a gradual part admits it" do
      expect(EdgeMatrix.kind(['"a"'], ["2"])).to eq(:stale)
      expect(EdgeMatrix.kind(["Dynamic[top]"], ["2"])).to eq(:withheld)
      expect(EdgeMatrix.kind(['"a" | 2'], ['"a"', "2"])).to eq(:sound)
      expect(EdgeMatrix.kind([], ["2"])).to eq(:unread)
    end
  end
end
