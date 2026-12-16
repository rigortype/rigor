# frozen_string_literal: true

require "spec_helper"
require "open3"

# ADR-139 gate EG1 (#3789): every field of Scope has a row in Scope::FieldPolicy, giving its class and the value it
# takes when an edge cannot prove what it holds. A field added to Scope#initialize without a row fails here, and so
# does a changed row: the expected table below is the ADR's (WD1), and a reclassification amends both.
RSpec.describe Rigor::Scope::FieldPolicy do
  let(:fields) { Rigor::Scope.instance_method(:initialize).parameters.map(&:last) }

  let(:expected) do
    {
      locals: %i[binding dynamic_top], ivars: %i[binding dynamic_top], cvars: %i[binding dynamic_top],
      globals: %i[binding dynamic_top],
      fact_store: %i[fact absent], indexed_narrowings: %i[fact absent], method_chain_narrowings: %i[fact absent],
      constant_narrowings: %i[fact absent], bot_guard_classes: %i[fact absent],
      struct_fold_safe_locals: %i[fact absent],
      declaration_sourced: %i[mark own_join], published_constant_sourced: %i[mark own_join],
      repeated_or_writes: %i[mark own_join], optimistic_locals: %i[mark own_join], optimistic_ivars: %i[mark own_join],
      local_origins: %i[mark own_join], ivar_origins: %i[mark own_join], guard_records: %i[mark own_join],
      construction_facts: %i[mark own_join],
      self_type: %i[frame entry], source_path: %i[frame entry], lexical_nesting: %i[frame entry],
      singleton_class_body: %i[frame entry], opaque_block_self: %i[frame entry], block_self_unknown: %i[frame entry],
      match_frame: %i[frame entry], declared_refinements: %i[frame entry],
      dynamic_origins: %i[side_table shared], void_origins: %i[side_table shared],
      plugin_typed_calls: %i[side_table shared], optimistic_origins: %i[side_table shared],
      environment: %i[environment entry], discovery: %i[environment entry]
    }.freeze
  end

  it "has a row for every field of Scope, and for nothing else" do
    expect(described_class::ROWS.keys.sort).to eq(fields.sort)
  end

  it "holds the ADR's class and fail-closed value for every field" do
    actual = described_class::ROWS.transform_values { |row| [row.fetch(:class), row.fetch(:fail_closed)] }
    expect(actual).to eq(expected)
  end

  it "gives each row the fail-closed value its class allows, and nothing else" do
    described_class::ROWS.each do |field, row|
      expect(row.keys).to eq(%i[class fail_closed run_point deferred_entry reason]), field.to_s
      expect(row[:fail_closed]).to eq(described_class::FAIL_CLOSED.fetch(row[:class])), field.to_s
    end
  end

  # ADR-138 gate G2 (#3779, slice R3): every row says what the field does at a run point and at a deferred entry, and
  # why. The expected cells are the behaviour R3 landed on; a behaviour slice that changes one amends both.
  describe "the run-point and deferred-entry columns (ADR-138 G2)" do
    let(:expected_cells) do
      # The fields a captured local's rebind (`Scope#with_local`) drops an entry from at a deferred entry.
      local_marks = %i[fact_store indexed_narrowings method_chain_narrowings bot_guard_classes declaration_sourced
                       published_constant_sourced optimistic_locals local_origins construction_facts]
      changed = %i[locals ivars globals constant_narrowings guard_records] + local_marks
      kept = (fields - changed).to_h { |field| [field, %i[keep keep]] }
      kept.merge(local_marks.to_h { |field| [field, %i[keep reset]] }).merge(
        locals: %i[keep restore], ivars: %i[restore restore], globals: %i[restore reset],
        constant_narrowings: %i[restore restore], guard_records: %i[reset reset]
      )
    end

    let(:populated) do
      t = Rigor::Type::Combinator
      str = t.nominal_of("String")
      none = t.constant_of(nil)
      local = Rigor::Analysis::FactStore::Target.local(:v)
      Rigor::Scope.empty(environment: Rigor::Environment.default)
                  .with_match_frame(closure_program.statements)
                  .with_local(:v, str)
                  .with_fact(Rigor::Analysis::FactStore::Fact.new(bucket: :local_binding, target: local,
                                                                  predicate: :truthy))
                  .with_indexed_narrowing(:local, :v, :k, str).with_method_chain_narrowing(:local, :v, :first, str)
                  .with_local_declaration_mark(:v).with_published_constant_mark(:local, :v)
                  .with_local_origin(:v, :probe).with_optimistic_local(:v, :probe)
                  .with_bot_guard_classes(:local, :v, ["String"]).with_construction_fact(:v, :synthesised)
                  .with_guarded_global(:$g, str, none).with_ivar(:@io, none).with_guarded_ivar(:@io, str, none)
                  .with_constant_narrowing("LIM", str, none).with_global(:$!, t.nominal_of("StandardError"))
                  .with_cvar(:@@c, str).with_ivar_origin(:@io, :probe).with_optimistic_ivar(:@io, :probe)
    end
    let(:closure_program) { Prism.parse("v = 1\npr = -> { v; $g; @io; LIM; $! }\nv = 2\n").value }

    it "gives every row a policy from ADR-138's set in both columns" do
      expect(described_class::RUN_POINT_POLICIES).to eq(%i[keep restore floor reset])
      described_class::ROWS.each do |field, row|
        expect(described_class::RUN_POINT_POLICIES).to include(row.fetch(:run_point)), field.to_s
        expect(described_class::RUN_POINT_POLICIES).to include(row.fetch(:deferred_entry)), field.to_s
      end
    end

    it "gives every row a reason" do
      described_class::ROWS.each do |field, row|
        expect(row.fetch(:reason)).to be_a(String).and(match(/\S/)), field.to_s
      end
    end

    it "holds the policy each field has today" do
      actual = described_class::ROWS.transform_values { |row| [row.fetch(:run_point), row.fetch(:deferred_entry)] }
      expect(actual).to eq(expected_cells)
    end

    # The cells tied to what the code does, both ways. `populated` holds an entry in every field the run-point
    # restore or a deferred entry can move, and in several the rows say are kept, so a cell that says `keep` for a
    # field that moves fails, and so does a cell that names a move the code does not make.
    def moved_fields(before, after)
      fields.reject do |field|
        mine = before.instance_variable_get(:"@#{field}")
        other = after.instance_variable_get(:"@#{field}")
        mine.equal?(other) || mine == other
      end
    end

    def not_kept(column) = described_class::ROWS.reject { |_, row| row.fetch(column) == :keep }.keys

    it "moves at the run-point restore exactly the fields whose run_point cell is not keep" do
      expect(moved_fields(populated, populated.forget_guard_narrowings).sort).to eq(not_kept(:run_point).sort)
    end

    it "moves at a lambda's entry exactly the fields whose deferred_entry cell is not keep" do
      lambda_node = closure_program.statements.body[1].value
      entered = Rigor::Inference::MatchRebinding.block_entry(populated, lambda_node, nil)
      expect(moved_fields(populated, entered).sort).to eq(not_kept(:deferred_entry).sort)
    end

    # The same over a typed program: every field a run-point restore or a deferred entry (a lambda, a block a call
    # stores, or one that runs later) moves while the program types has a cell that is not `keep`.
    # A lambda, a block a call stores, or a block that runs later.
    def deferred_entry?(scope, block, call)
      inference = Rigor::Inference
      return true if block.is_a?(Prism::LambdaNode)
      return false unless call.is_a?(Prism::CallNode)

      inference::StoredBlockCall.stores_block?(call) ||
        (block.is_a?(Prism::BlockNode) && inference::DeferredCaptureWrites.deferred?(block, call, scope))
    end

    # Types `source`, recording into `seen` the fields each deferred entry and each run-point restore moves. A Scope
    # is frozen, so the restore is recorded by redefining the method for the call only.
    def record_moves(source, seen)
      allow(Rigor::Inference::MatchRebinding).to receive(:block_entry).and_wrap_original do |original, scope, *rest|
        entered = original.call(scope, *rest)
        seen[:deferred_entry].merge(moved_fields(scope, entered)) if deferred_entry?(scope, rest[0], rest[1])
        entered
      end
      restore = Rigor::Scope.instance_method(:forget_guard_narrowings)
      spec = self
      Rigor::Scope.define_method(:forget_guard_narrowings) do
        restore.bind_call(self).tap { |restored| seen[:run_point].merge(spec.moved_fields(self, restored)) }
      end
      Rigor::Inference::ScopeIndexer.index(Prism.parse(source).value,
                                           default_scope: Rigor::Scope.empty(environment: Rigor::Environment.default))
    ensure
      Rigor::Scope.define_method(:forget_guard_narrowings, restore) if restore
    end

    # The same over a typed program: every field a run-point restore or a deferred entry moves while the program
    # types has a cell that is not `keep`.
    it "moves, over a typed program, only fields whose cell is not keep" do
      seen = Hash.new { |table, column| table[column] = Set.new }
      record_moves(File.read(File.expand_path("../../fixtures/run_point/deferred_entry_fields.rb", __dir__)), seen)

      expect(seen[:run_point].to_a - not_kept(:run_point)).to eq([])
      expect(seen[:deferred_entry].to_a - not_kept(:deferred_entry)).to eq([])
      expect(seen[:run_point]).to include(:globals, :ivars, :constant_narrowings, :guard_records)
      expect(seen[:deferred_entry]).to include(:locals, :declaration_sourced, :indexed_narrowings, :local_origins)
    end
  end

  # EG1 at load: `scope.rb` calls `check!` with Scope#initialize's fields.
  describe ".check!" do
    it "passes for Scope's own fields" do
      expect(described_class.check!(fields)).to be_nil
    end

    it "raises for a field without a row" do
      expect { described_class.check!(fields + [:new_field]) }.to raise_error(ArgumentError, /new_field/)
    end

    it "raises for a row naming no field" do
      expect { described_class.check!(fields - [:locals]) }.to raise_error(ArgumentError, /locals/)
    end

    it "runs when scope.rb loads" do
      script = 'require "rigor/scope/field_policy"; m = Rigor::Scope::FieldPolicy; m.send(:remove_const, :ROWS); ' \
               'm.const_set(:ROWS, {}.freeze); require "rigor/scope"'
      lib = File.expand_path("../../../lib", __dir__)
      _out, err, status = Open3.capture3(RbConfig.ruby, "-I", lib, "-e", script, stdin_data: "")
      expect(status.success?).to be(false)
      expect(err).to include("fields without a row")
    end
  end

  # A portable `LoopValueRecord` answers a scope `same_state?` accepts, so a field it skipped would hand a value typed
  # under one state to a scope in another.
  describe ".same_state?" do
    let(:scope) { Rigor::Scope.empty }

    it "holds for a copy" do
      expect(described_class.same_state?(scope, scope.dup)).to be(true)
    end

    it "fails for two scopes that differ in any one field" do
      described_class::ROWS.each_key do |field|
        other = scope.dup
        other.instance_variable_set(:"@#{field}", Object.new)
        expect(described_class.same_state?(scope, other)).to be(false), field.to_s
      end
    end
  end
end
