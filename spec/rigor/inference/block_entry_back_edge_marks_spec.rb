# frozen_string_literal: true

require "spec_helper"
require "prism"

# Issue #3786 — two of the three block-entry back-edge drops (`Scope#entering_block_without_back_edge_marks`)
# had no example that fails when the call is replaced by the unchanged scope: the statement entry's drop is
# pinned by `popped_element_mark_spec.rb`'s back-edge examples, because the evaluator records the block
# bodies it enters and every diagnostic shape reaches the drop through there. The other two entries are
# pinned here at the entry itself:
#
# - the expression typer's (`ExpressionTyper#block_entry_scope`, used by the block-return and break-arm
#   passes), and
# - the scope indexer's (`ScopeIndexer::NodePropagation.unentered_block_entry`, used for the
#   class-creating and `refine` blocks its walk propagates into).
#
# A mutant survey is why these are entry-level: with either call replaced by the unchanged scope, every
# integration shape tried (a statement block, a class-creating block, a `refine` block, a block in value
# position) still drops the mark — through the statement entry's recording, or through the join/shadow
# mechanics of the passes that re-evaluate the body — so no diagnostic example separates the three sites.
# What each entry owes is the same contract the statement entry owes: a block that writes a marked local
# enters without that local's back-edge marks (both kinds), and a block that leaves a local alone keeps
# them. The writes must sit in a `def` body here: `OperandEffects.written_variables` counts a write only
# at or below the depth the walk is at, and a captured write inside a bare block parses at depth 0.
RSpec.describe "the typer and indexer block entries drop back-edge marks (#3786)" do
  let(:nilable) do
    Rigor::Type::Combinator.union(
      Rigor::Type::Combinator.nominal_of("String"),
      Rigor::Type::Combinator.constant_of(nil)
    )
  end
  let(:marked_scope) do
    Rigor::Scope.empty
                .with_local(:v, nilable).with_popped_element_mark(:v)
                .with_local(:w, nilable).with_popped_element_mark(:w)
                .with_local(:g, nilable).with_gradual_narrowing_mark(:g)
  end

  # [call_node, block_node] of the `head` call in a `def` that binds v/w/g first, so the block's writes
  # to them are captures.
  def call_and_block(head)
    source = "def t(n)\n  v = nil\n  w = nil\n  g = nil\n  #{head}\nend"
    stmt = Prism.parse(source).value.statements.body.first.body.body.last
    call = stmt.is_a?(Prism::LocalVariableWriteNode) ? stmt.value : stmt
    [call, call.block]
  end

  def expect_dropped(entry)
    expect(entry.declaration_sourced?(:popped_element, :v)).to be(false)
    expect(entry.declaration_sourced?(:gradual_narrowing, :g)).to be(false)
    expect(entry.declaration_sourced?(:popped_element, :w)).to be(true)
  end

  it "the typer's entry drops the marks of locals the block writes, and keeps the rest" do
    call, block = call_and_block("n.times { v.upcase; v = nil; w.upcase; g.upcase; g = nil }")
    typer = Rigor::Inference::ExpressionTyper.new(scope: marked_scope)

    expect_dropped(typer.send(:block_entry_scope, block, nil, call_node: call))
  end

  it "the indexer's entry drops the written locals' marks, and keeps the rest" do
    klass = "k = Class.new do\n    v.upcase\n    v = nil\n    w.upcase\n    g.upcase\n    g = nil\n  end"
    call, block = call_and_block(klass)

    entry = Rigor::Inference::ScopeIndexer::NodePropagation
            .send(:unentered_block_entry, call, block, {}, marked_scope)
    expect_dropped(entry)
  end

  it "both entries keep every mark for a block that writes no marked local" do
    call, block = call_and_block("n.times { v.upcase; w.upcase; g.upcase }")
    typer = Rigor::Inference::ExpressionTyper.new(scope: marked_scope)
    typer_entry = typer.send(:block_entry_scope, block, nil, call_node: call)

    class_call, class_block = call_and_block("k = Class.new do\n    v.upcase\n  end")
    indexer_entry = Rigor::Inference::ScopeIndexer::NodePropagation
                    .send(:unentered_block_entry, class_call, class_block, {}, marked_scope)

    [typer_entry, indexer_entry].each do |entry|
      expect(entry.declaration_sourced?(:popped_element, :v)).to be(true)
      expect(entry.declaration_sourced?(:popped_element, :w)).to be(true)
      expect(entry.declaration_sourced?(:gradual_narrowing, :g)).to be(true)
    end
  end
end
