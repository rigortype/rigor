# frozen_string_literal: true

module Rigor
  module Inference
    module MethodDispatcher
      module OverloadReach
        # ADR-140 WD1 (#3790) — whether every value of an argument list is proven to reach an arm. For a list of single
        # types, reaching one is the proof. A list read whole stands for every combination of its members, and an arm it
        # reaches may take only some of them, so a member no arm takes has to be looked for.
        #
        # That each member is taken by some arm is no proof with two arguments read whole: `(Integer, String)` and
        # `(String, Integer)` take every member, and not two Integers. So one argument is spelled out, and for each of
        # its members one arm must take every combination of the others. The work is linear in the members, and a
        # cover that needs two arguments spelled out at once is left unproven.
        module Coverage
          module_function

          # `steps` are the arms the list reaches.
          def proven?(list, steps)
            by_partial = steps.flat_map(&:bindings).group_by { |found| partial(found) }
            return true if by_partial.key?([])

            list.each_with_index.any? do |element, index|
              # What takes every combination of the other arguments, and part of this one.
              found = by_partial.fetch([index], []).map { |verdicts| verdicts[index] }
              element.reads.each_index.all? { |member| found.any? { |verdicts| verdicts[member] != :none } }
            end
          end

          # The positions of the arguments one binding takes only some members of. An argument past the binding's
          # parameters is one it does not read.
          def partial(found) = found.each_index.select { |position| found[position].include?(:none) }

          private_class_method :partial
        end
      end
    end
  end
end
