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
        # its members one arm must take every combination of the others. The count stays linear in the members, and a
        # cover that needs two arguments spelled out at once is left unproven.
        module Coverage
          module_function

          # `steps` are the arms the list reaches.
          def proven?(list, steps)
            bindings = steps.flat_map(&:bindings)
            return true if bindings.any? { |found| covers?(found) }

            list.each_with_index.any? do |element, index|
              element.reads.each_index.all? do |member|
                bindings.any? { |found| covers?(found, index, member) }
              end
            end
          end

          # Whether one binding takes every combination, or every one with `member` at `index` where those are given.
          # An argument past the binding's parameters is one it does not read.
          def covers?(found, index = nil, member = nil)
            found.each_with_index.all? do |verdicts, position|
              position == index ? verdicts[member] != :none : verdicts.none?(:none)
            end
          end

          private_class_method :covers?
        end
      end
    end
  end
end
