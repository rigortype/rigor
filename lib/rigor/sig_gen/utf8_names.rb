# frozen_string_literal: true

require_relative "../source/utf8_text"
require_relative "classification"

module Rigor
  module SigGen
    # Issue #4222 — an `.rbs` file is UTF-8, so the raw bytes of a name in another encoding would make the whole file
    # unreadable. This withholds everything inside a class whose header would hold such a name: its own, an enclosing
    # class's, or the superclass of either.
    module Utf8Names
      module_function

      # `candidates` without the class shells of such classes, and with each emittable member of one replaced by what
      # the block returns for it.
      def withhold(candidates)
        superclasses = candidates.each_with_object({}) { |candidate, acc| acc.merge!(candidate.class_superclasses) }
        withheld = Hash.new { |memo, name| memo[name] = !header?(name, superclasses) }
        candidates.map do |candidate|
          shells = candidate.class_shells.reject { |name| withheld[name] }
          candidate = candidate.with_class_shells(shells) if shells.size != candidate.class_shells.size
          emittable = Classification::EMITTABLE.include?(candidate.classification)
          emittable && candidate.class_name && withheld[candidate.class_name] ? yield(candidate) : candidate
        end
      end

      # Whether every header written around a member of the class `name` is UTF-8 text.
      def header?(name, superclasses)
        segments = name.split("::")
        headers = segments.each_index.map { |index| segments[0..index].join("::") }
        [*headers, *superclasses.values_at(*headers).compact].all? { |text| Source::Utf8Text.utf8?(text) }
      end
      private_class_method :header?
    end
  end
end
