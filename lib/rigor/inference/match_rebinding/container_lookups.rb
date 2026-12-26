# frozen_string_literal: true

require "prism"

require_relative "../../type"
require_relative "../../typing_state"
require_relative "../chain_read_stability"
require_relative "../refined_dispatch/own_method"
require_relative "operands"

module Rigor
  module Inference
    module MatchRebinding
      # The lookups of a core Array or Hash, read by the pass that settles a loop's head ({ReenteredSpecials}) and by
      # nothing else. `items[i]` runs no match, while `s[re]` on a String does, so {Calls} forgets the match globals
      # past a lookup by its name; in the pass that would give up the head of every index loop, so there a lookup on one
      # of these keeps them ({.keeps?}).
      #
      # The answer can be wrong: a flow type can be stale (#1380), and an argument, a receiver or a Hash's default block
      # may run a match of its own. In the pass that leaves the head as the scope before the loop binds it, which is
      # how it reads without {ReenteredSpecials}, so it adds no report. Anywhere else it would keep a `$1` Ruby has
      # rebound, and a test of it would fold to the arm Ruby does not take, so no statement outside the pass is read so.
      #
      # A head left with a `nil` it should have given up reports every read of it (#1375), so a lookup keeps the match
      # globals only where none bound may be `nil`: `out << $1.upcase if i > 0; table.index(items[i][pattern])` past a
      # failed match gives the head up.
      module ContainerLookups
        NAMES = Set[:[], :slice, :index, :rindex, :[]=].freeze
        CLASSES = %w[Array Hash].freeze
        private_constant :NAMES, :CLASSES

        module_function

        # True when, in the pass, `call_node` is one of {NAMES} on a receiver whose type under `scope` is proven an
        # Array or a Hash ({.classes}), the project defines the name on neither the class, a subclass of it nor a
        # refinement, and no match global `scope` binds may be `nil`.
        def keeps?(call_node, scope)
          name = call_node.name
          return false if scope.nil? || !NAMES.include?(name) || call_node.receiver.nil?
          return false if !TypingState.current[ReenteredSpecials::IN_PASS] || nil_match_global?(scope)

          classes = classes(Operands.node_type(call_node.receiver, scope))
          !classes.nil? && !ChainReadStability.refined?(name, scope) &&
            classes.none? { |class_name| project_defines?(class_name, name, scope) }
        end

        # The names among {CLASSES} a value of `type` may be an instance of, or nil when it may be anything else: a
        # nominal Array or Hash, a tuple or hash shape, a refinement or difference of one, a union of nothing but those,
        # an intersection with one. A project subclass is not one, nor is an untyped value.
        def classes(type)
          case type
          when Type::Tuple then ["Array"]
          when Type::HashShape then ["Hash"]
          when Type::Nominal then core_class(type.class_name.to_s)
          when Type::Refined, Type::Difference then classes(type.base)
          when Type::Intersection then type.members.filter_map { |member| classes(member) }.first
          when Type::Union
            members = type.members.map { |member| classes(member) }
            members.flatten.uniq unless members.include?(nil)
          end
        end

        # What a value of `type` still is after any in-place mutation, which cannot change its class: an Array or a
        # Hash of `element`s, or nil when `type` is not proven one of the two ({.classes}).
        def widest(type, element)
          case classes(type)
          when ["Array"] then Type::Combinator.nominal_of("Array", type_args: [element])
          when ["Hash"] then Type::Combinator.nominal_of("Hash", type_args: [element, element])
          end
        end

        def core_class(name) = CLASSES.include?(name) ? [name] : nil

        def nil_match_global?(scope)
          scope.globals.any? { |name, bound| scope.match_data_global?(name) && admits_nil?(bound) }
        end

        def admits_nil?(type)
          case type
          when Type::Constant then type.value.nil?
          when Type::Union then type.members.any? { |member| admits_nil?(member) }
          else false
          end
        end

        # Whether the project's source defines `name` on `class_name` or on a class that may be below it, whose instance
        # a value typed as the class may be. Reopening the class for another method does not count.
        def project_defines?(class_name, name, scope)
          return true if scope.discovered_method_through_ancestors?(class_name, name, :instance)

          RefinedDispatch::OwnMethod.each_subclass(scope, class_name, possible_only: true) do |subclass|
            return true if scope.discovered_method_through_ancestors?(subclass, name, :instance)
          end
          false
        end
        private_class_method :core_class, :nil_match_global?, :admits_nil?, :project_defines?
      end
    end
  end
end
