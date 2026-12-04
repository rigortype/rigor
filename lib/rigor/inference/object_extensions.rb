# frozen_string_literal: true

module Rigor
  module Inference
    # Issue #3567 (ADR-136 WD3, ADR-119 A3) — whether a module name a mixin call off a constant and off lexical `self`
    # spells, or the indexer marked object-extended, may stand for a module the tables cannot name: a constant alias
    # (`L = Loud`), a copy (`Loud.dup`), a constant written under another namespace, an argument that names no
    # constant (`?`). Such a mixin may add any module, so its reader opens every name. A module RBS knows is a
    # library's, whose surface the chain reads.
    #
    # `DefinerCandidates.object_extended` asks {.undeclared?} of every marked name; `References::ReverseAncestry` asks
    # {.undeclared_spelling?} of every spelling its mixin scan read. One test, two readers of the same calls.
    module ObjectExtensions
      module_function

      # Whether the marked name `owner` stands for a module no declaration names. A name some marked declared module
      # shares a last segment with is one more spelling of it (`NS::M` beside `M`, the candidates a constant written
      # inside `module NS` resolves to). `marked` is the envelope buckets carrying the object-extended mark.
      def undeclared?(scope, owner, marked)
        return true if bound?(scope, owner)
        return false if declared_module?(marked[owner])

        segment = owner.split("::").last
        spelled = marked.any? do |other, bucket|
          other != owner && declared_module?(bucket) && other.split("::").last == segment
        end
        !spelled && !Rigor::Reflection.rbs_class_known?(owner, scope: scope)
      end

      # Whether `spelling` may be a module the tables cannot name: the constant census binds it, or no module the
      # project declares (`module_names`) ends in it and RBS knows no module of the name.
      def undeclared_spelling?(scope, spelling, module_names)
        return true if bound?(scope, spelling)
        return false if module_names.any? { |name| name == spelling || name.end_with?("::#{spelling}") }

        !Rigor::Reflection.rbs_class_known?(spelling, scope: scope)
      end

      # Whether a constant write the census records binds `name`, as written or under a namespace.
      def bound?(scope, name)
        scope.bound_constant_names(name).any? do |bound|
          bound == name || bound.end_with?("::#{name}") || name.end_with?("::#{bound}")
        end
      end

      def declared_module?(bucket) = !bucket.nil? && bucket.key?(Scope::DiscoveryIndex::ENVELOPE_MODULE_MARK)
    end
  end
end
