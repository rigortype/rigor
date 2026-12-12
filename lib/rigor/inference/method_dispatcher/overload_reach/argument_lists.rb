# frozen_string_literal: true

require_relative "../../../type"
require_relative "priors"

module Rigor
  module Inference
    module MethodDispatcher
      module OverloadReach
        # ADR-140 WD1 (#3790) — the argument lists a call stands for: one per combination of the members of its union
        # arguments and of its `Dynamic` arguments' facets, since the runtime takes an arm per value. Past {CAP} lists
        # every argument is read whole, as one list, so the count never grows past the cap.
        module ArgumentLists
          # ADR-1's overload-candidate cap.
          CAP = 8

          # One argument of one list. `reads` holds the types the oracle reads: one, or every member of an argument read
          # whole. `given` is the plain union member or argument they came from, which keeps the `Dynamic` of a facet
          # member so a bound type variable stays gradual; `gradual` marks a facet member.
          Element = Data.define(:reads, :given, :gradual) do
            def whole? = reads.size > 1
          end

          module_function

          def of(args)
            choices = args.map { |arg| elements(arg) }
            if choices.reduce(1) { |count, members| count * members.size } > CAP
              return [choices.zip(args).map { |members, arg| whole(members, arg) }]
            end

            choices.reduce([[]]) do |partials, members|
              partials.flat_map { |partial| members.map { |member| partial + [member] } }
            end
          end

          def elements(arg)
            case arg
            when Type::Union then arg.members.flat_map { |member| elements(member) }
            when Type::Dynamic then facet_elements(arg)
            else [Element.new([arg], arg, false)]
            end
          end

          # A bare `Dynamic`, or one whose facet is only `nil`, is read as given.
          def facet_elements(arg)
            facet = arg.static_facet
            members = facet.is_a?(Type::Union) ? facet.members : [facet]
            members = Type::Combinator.untyped?(arg) ? [] : Priors.facet_members(members)
            return [Element.new([arg], arg, false)] if members.empty?

            members.flat_map { |member| elements(member) }.map { |element| element.with(given: arg, gradual: true) }
          end

          def whole(members, arg)
            Element.new(members.flat_map(&:reads).uniq, arg, members.any?(&:gradual))
          end

          private_class_method :elements, :facet_elements, :whole
        end
      end
    end
  end
end
