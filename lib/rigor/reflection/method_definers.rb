# frozen_string_literal: true

module Rigor
  # {Reflection}'s definer read for the features that list or edit definitions (ADR-119, amendment 2026-12-02;
  # #143 `textDocument/definition`, #2730 references): {.method_definers} answers which project classes and modules
  # may define a method a receiver class answers, as {SymbolId}s, with the two verdicts a consumer must keep apart.
  # It is engine-facing: no plugin contract covers it yet (`docs/internal-spec/reflection.md`).
  #
  # This file requires nothing from `inference/`: `Reflection` loads on the engine-free `rigor effects` path
  # (ADR-104), whose probe budgets the files under that directory. `Inference::DefinerResolution` is loaded by
  # `rigor/scope`, which every caller holding a `Scope` has already required.
  module Reflection
    # One method of one owner. `to_s` spells it as ADR-46 spells a symbol: `"Owner#name"` on the instance side,
    # `"Owner.name"` on the singleton side. `owner` is a String and `name` a Symbol whatever the caller passed.
    SymbolId = Data.define(:owner, :name, :side) do
      def initialize(owner:, name:, side:)
        raise ArgumentError, "unknown side #{side.inspect}" unless METHOD_DEFINER_KINDS.include?(side)

        super(owner: owner.to_s.freeze, name: name.to_sym, side: side)
      end

      def to_s = "#{owner}#{side == :singleton ? '.' : '#'}#{name}"
    end

    # What {.method_definers} answers.
    #
    # - `candidate_set` — the `Inference::DefinerResolution::Candidates` value itself: the hits in chain order,
    #   the unnamed and object-extended modules, the external entries that may answer, `tainted`, `declined` and
    #   `incomplete`.
    # - `targets` — every project candidate as a {SymbolId}: the hits, then the unnamed mixins, then the
    #   object-extended modules. A consumer answers all of them or none, and never the first.
    # - {#known?} — ADR-119's verdict: the tables hold one definer and nothing they record contradicts it.
    # - {#closed?} — what a feature that edits reads: {#known?}, no taint, and no `def` of the name that discovery
    #   files under no owner ({#unowned_def?}). It is never true where {#known?} is false.
    MethodDefiners = Data.define(:candidate_set, :targets, :unowned_def) do
      def known? = candidate_set.known

      # Whether some project file holds a `def` of the name in a block (`class_eval do`, `included do`, a
      # `Class.new` block), which discovery's range rows file under no owner. Such a `def` may land on any class.
      def unowned_def? = unowned_def

      def closed? = known? && candidate_set.tainted.empty? && !unowned_def
    end

    METHOD_DEFINER_KINDS = %i[instance singleton].freeze
    private_constant :METHOD_DEFINER_KINDS

    module_function

    # ADR-119, amendment 2026-12-02 (A1, A6) — the candidates that may define `method_name` for a receiver whose
    # static class is `class_name`, on `kind`'s side (`:instance`, or `:singleton` for the class object).
    #
    # `known?` and `closed?` are two facts. `known?` is `Inference::DefinerResolution.resolve`'s `Known` under the
    # `:site` question, unchanged. `closed?` also needs no taint and no unowned `def` of the name; the red team's
    # `Known` sets that Ruby contradicts (a hook that mixes in through a helper, a removal after the `def`, an
    # object extended in a method body, a `def` in a `class_eval` block) are all not closed.
    #
    # The unowned-`def` test reads the range rows of every file by name, with no site: a `def` in a block that a
    # def handle of the same file attributes to a class still counts. It can only withhold `closed?`.
    def method_definers(class_name, method_name, kind:, scope:)
      raise ArgumentError, "unknown kind #{kind.inspect}" unless METHOD_DEFINER_KINDS.include?(kind)

      name = method_name.to_sym
      set = Inference::DefinerResolution.candidate_set(scope, class_name.to_s, name, kind)
      MethodDefiners.new(candidate_set: set, targets: definer_targets(set, name),
                         unowned_def: unowned_def?(scope, name))
    end

    # The hits keep the side of their chain entry; a module beside the set answers from its instance side. A
    # module that is both an unnamed mixin and object-extended is one target.
    def definer_targets(set, name)
      hits = set.hits.map { |hit| SymbolId.new(owner: hit.owner, name: name, side: hit.side) }
      modules = (set.unnamed + set.extended).map { |owner| SymbolId.new(owner: owner, name: name, side: :instance) }
      (hits + modules).uniq.freeze
    end

    # A range row with a name and no side is a `def` (or a literal `define_method`) written in a block; a
    # top-level `def` has a side. The answer reads every file's rows, so a recording files the name edge
    # `defines:<name>`.
    def unowned_def?(scope, name)
      Analysis::DependencyRecorder.read_name(:defines, name.to_s) if Analysis::DependencyRecorder.active?
      scope.discovered_deferred_ranges.each_value.any? do |rows|
        rows.any? { |(_start, _finish, row_name, kind, _owner)| row_name == name && kind.nil? }
      end
    end

    private_class_method :definer_targets, :unowned_def?
  end
end
