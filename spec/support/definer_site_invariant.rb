# frozen_string_literal: true

# ADR-119, amendment 2026-12-02 — the invariant between the two entries of the candidate-set read, checked over
# every class, method name and side a scope's discovery tables hold: `candidate_set(...).known` is true exactly
# where `resolve(..., question: :site)` answers `Known`, the `Known` owner is one of the set's hits, and `declined`
# is nil exactly where the set is known.
module DefinerSiteInvariant
  SIDES = %i[instance singleton].freeze

  module_function

  def violations(scope)
    resolution = Rigor::Inference::DefinerResolution
    questions(scope).filter_map do |klass, name, side|
      set = resolution.candidate_set(scope, klass, name, side)
      owner = case resolution.resolve(scope, klass, name, side, question: :site)
              in Rigor::Inference::DefinerResolution::Known(answer: _, owner:) then owner
              in Rigor::Inference::DefinerResolution::UNKNOWN | Rigor::Inference::DefinerResolution::ABSENT then nil
              end
      next if set.known == !owner.nil? && set.declined.nil? == set.known &&
              (owner.nil? || set.hits.map(&:owner).include?(owner))

      "#{klass} #{side} #{name}: known=#{set.known} declined=#{set.declined.inspect} resolve owner=#{owner.inspect} " \
        "hits=#{set.hits.map(&:owner)}"
    end
  end

  def questions(scope)
    discovery = scope.discovery
    tables = [discovery.discovered_def_nodes, discovery.discovered_singleton_def_nodes, discovery.discovered_methods]
    classes = (tables.flat_map(&:keys) + discovery.discovered_classes.keys).uniq
    classes -= [Rigor::Inference::ScopeIndexer::TOP_LEVEL_DEF_KEY]
    names = tables.flat_map { |table| table.values.flat_map(&:keys) }.uniq
    classes.product(names, SIDES)
  end
end
