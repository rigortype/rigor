# frozen_string_literal: true

module Rigor
  module Inference
    # Issue #3567 (ADR-136 WD3, ADR-119 A3) — whether a module name a mixin call off a constant and off lexical `self`
    # spells, or the indexer marked object-extended, may stand for a module the tables cannot name, so that the mixin
    # may add any module and its reader opens every name. Two spellings may: an argument that names no constant (`?`,
    # `obj.extend(Loud.dup)`), and a name the constant census binds, as written or through a namespace it binds
    # (`L = Loud; obj.extend(L)`, `NS = Loud; obj.extend(NS::Inner)`). A constant write is the one way a project can
    # make a constant name another module.
    #
    # Every other spelling names a module the project declares, which is read as itself, or a constant path the
    # project neither declares nor writes (`logger.extend(SomeGem::TaggedLogging)`, `config.include
    # FactoryBot::Syntax::Methods`): a library's module, which adds nothing the project defines. The chain reads a
    # module RBS knows (`DefinerCandidates.opaque_chain?`).
    #
    # `DefinerCandidates.object_extended` asks {.undeclared?} of every marked name, over the fold's census.
    # `References::ReverseAncestry#alias_bound?` asks the same of every spelling its mixin scan read, over a census of
    # every Ruby file of the corpus (`References::CorpusCensus`), which the definition lane does not read.
    module ObjectExtensions
      module_function

      # The name the indexer marks for a mixin argument that names no constant (`ScopeIndexer::MixinAccumulator`).
      UNNAMED = "?"

      # Whether the marked name `owner` may stand for any module.
      def undeclared?(scope, owner) = owner == UNNAMED || bound_path?(scope, owner)

      # Whether a constant write the census records binds `path` or one of its namespaces, as written or under a
      # namespace the write sits in (a write `NS::L` binds the spelling `L` read inside `NS`).
      def bound_path?(scope, path)
        segments = path.split("::")
        (1..segments.size).any? do |count|
          prefix = segments.first(count).join("::")
          scope.bound_constant_names(prefix).any? { |bound| bound == prefix || bound.end_with?("::#{prefix}") }
        end
      end
    end
  end
end
