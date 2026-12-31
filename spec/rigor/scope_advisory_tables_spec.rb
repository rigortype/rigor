# frozen_string_literal: true

require "spec_helper"

# ADR-129 WD1 — the four advisory tables on `Scope` are bound Tables: every entry write and read goes through Scope and
# is journaled while a capture is open, keyed on `[store, node]`, so a later `type_of` memo can validate the reads and
# replay the writes of a stored computation.
RSpec.describe "Scope's advisory tables as bound journaled Tables (ADR-129 stage 2)" do
  let(:state) { Rigor::TypingState.current }
  let(:scope) { Rigor::Scope.empty }
  let(:node) { Prism.parse("foo").value.statements.body.first }
  let(:absent) { Rigor::TypingState::ABSENT }

  def slot(name) = Rigor::TypingState.slot(name).index

  def captured
    state.open_capture
    begin
      yield
    ensure
      _, records = state.close_capture
    end
    records.each_slice(4).to_a
  end

  it "declares the five tables as bound Tables" do
    %i[dynamic_origins void_origins plugin_typed_calls optimistic_origins sequence_doubts].each do |name|
      declared = Rigor::TypingState.slot(name)
      expect([declared.kind, declared.bound]).to eq([:table, true])
    end
  end

  {
    dynamic_origins: %i[record_dynamic_origin dynamic_origin cause],
    void_origins: %i[record_void_origin void_origin origin],
    optimistic_origins: %i[record_optimistic_origin optimistic_origin cause]
  }.each do |table, (writer, reader, value)|
    it "journals #{table}: a miss as ABSENT, the write, and the read of the written entry" do
      store = scope.public_send(table)
      records = captured do
        expect(scope.public_send(reader, node)).to be_nil
        scope.public_send(writer, node, value)
        expect(scope.public_send(reader, node)).to eq(value)
      end
      expect(records).to eq(
        [
          [:read, slot(table), [store, node], absent],
          [:write, slot(table), [store, node], value],
          [:read, slot(table), [store, node], value]
        ]
      )
    end
  end

  it "journals plugin_typed_calls through record_plugin_typed_call and plugin_typed_call?" do
    store = scope.plugin_typed_calls
    records = captured do
      expect(scope.plugin_typed_call?(node)).to be(false)
      scope.record_plugin_typed_call(node)
      expect(scope.plugin_typed_call?(node)).to be(true)
    end
    table = slot(:plugin_typed_calls)
    expect(records).to eq(
      [[:read, table, [store, node], absent], [:write, table, [store, node], true], [:read, table, [store, node], true]]
    )
  end

  it "journals sequence_doubts through its writer and reader, and has every node asked while a capture is open" do
    store = scope.sequence_doubts
    expect(scope.sequence_doubts?).to be(false)
    records = captured do
      expect([scope.sequence_doubts?, scope.sequence_doubt?(node)]).to eq([true, false])
      scope.record_sequence_doubt(node)
      expect(scope.sequence_doubt?(node)).to be(true)
    end
    table = slot(:sequence_doubts)
    expect(records).to eq(
      [[:read, table, [store, node], absent], [:write, table, [store, node], true], [:read, table, [store, node], true]]
    )
    expect(scope.sequence_doubts?).to be(true)
  end

  it "journals sequence_doubts through record_falsey_edge and falsey_edge_members" do
    store = scope.sequence_doubts
    members = [:member].freeze
    records = captured do
      expect(scope.falsey_edge_members(node)).to be_nil
      scope.record_falsey_edge(node, members)
      expect(scope.falsey_edge_members(node)).to eq(members)
    end
    table = slot(:sequence_doubts)
    expect(records).to eq(
      [[:read, table, [store, node], absent], [:write, table, [store, node], members],
       [:read, table, [store, node], members]]
    )
  end

  it "names the isolated copy, not the original, after with_isolated_side_tables" do
    isolated = scope.with_isolated_side_tables
    records = captured { isolated.record_dynamic_origin(node, :cause) }
    expect(records.map { |record| record[2][0] }).to all(equal(isolated.dynamic_origins))
    expect(isolated.dynamic_origins).not_to equal(scope.dynamic_origins)
  end

  it "logs nothing while no capture is open" do
    journal = state.instance_variable_get(:@journal)
    before = journal.size
    scope.record_dynamic_origin(node, :cause)
    scope.dynamic_origin(node)
    expect(journal.size).to eq(before)
  end

  it "keys a record on a frozen pair naming the very store, compared by identity" do
    store = scope.dynamic_origins
    records = captured { scope.record_dynamic_origin(node, :cause) }
    key = records.first[2]
    expect(key).to be_frozen
    expect(key[0]).to equal(store)
  end

  it "refuses a bound Table declared run-scoped" do
    expect { Rigor::TypingState.table(:scope_advisory_spec_probe, reason: "x", bound: true, run_scoped: true) }
      .to raise_error(ArgumentError, /bound/)
  end
end
