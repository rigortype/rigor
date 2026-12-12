# frozen_string_literal: true

require_relative "../../../type"
require_relative "../keyword_arguments"
require_relative "../receiver_affinity"
require_relative "pinned_parameter"

module Rigor
  module Inference
    module MethodDispatcher
      module OverloadReach
        # ADR-140 WD4 (#3790) — the named priors. P1 and P2 drop an arm or a list and never add or pick one. P3 is the
        # ADR's temporary exception, the one row that picks. {ROWS} gives each row its reason, its row of
        # `spec/integration/fixtures/overload_reach/` and what removes it.
        module Priors
          ROWS = {
            p1: {
              reason: "an argument with no evidence for a value or a shape does not reach an arm pinned to one while " \
                      "another arm is reached: `/re/.match?(untyped)` is no evidence for `(nil) -> false`",
              fixture: "prior_value_pin",
              removed_when: "such calls stay typed without it; in ADR-140's shadow run about 20 sites per corpus " \
                            "turned from `bool` into `Dynamic[bool]`"
            },
            p2: {
              reason: "a `Dynamic` facet's `nil` is usually the join of an arm no call takes, so it makes no list",
              fixture: "prior_facet_nil",
              removed_when: "a facet no longer carries the `nil` of an arm the call cannot take " \
                            "(`Integer(untyped)`'s `exception:` arm)"
            },
            p3: {
              reason: "a `bot` argument reads the receiver-affinity arm, so a recursion whose fuel ran out keeps its " \
                      "return",
              fixture: "prior_bot_argument",
              removed_when: "a `bot`-propagation experiment keeps the recursion pins and adds no diagnostic in " \
                            "`tool/engine_diag_diff.rb`"
            }
          }.each_value(&:freeze).freeze

          module_function

          # P1 — whether `read` gives no evidence for what `param` pins: a bare `Dynamic`, an Array of unknown arity at
          # a tuple, or a Hash of unknown keys at a record. The caller asks only for a pair the oracle left undecided.
          def unevidenced?(param, read, reading)
            override = reading.overrides[param.name]
            return Type::Combinator.untyped?(read) && pinned_carrier?(override) if override

            loader = reading.context.loader
            return false unless PinnedParameter.pinned?(param.type, loader)

            Type::Combinator.untyped?(read) || PinnedParameter.unread_shape?(param.type, read, loader)
          end

          # P1 — the steps of one list without its unevidenced ones, unless nothing else is reached.
          def drop_unevidenced(steps)
            evidenced = steps.reject(&:unevidenced)
            evidenced.empty? ? steps : evidenced
          end

          # P2 — a `Dynamic` facet's members that make a list.
          def facet_members(members) = members.reject { |member| KeywordArguments.nil_member?(member) }

          # P3 — the one step whose arm {ReceiverAffinity} orders first.
          def bottom_pick(steps, call)
            return steps if steps.size < 2

            first = ReceiverAffinity.reorder(steps.map { |step| step.arm.overloads.first },
                                             self_type: call.self_type, environment: call.environment).first
            steps.select { |step| step.arm.overloads.first.equal?(first) }
          end

          def pinned_carrier?(type)
            case type
            when Type::Constant, Type::Tuple, Type::HashShape then true
            when Type::Union then type.members.all? { |member| pinned_carrier?(member) }
            else false
            end
          end

          private_class_method :pinned_carrier?
        end
      end
    end
  end
end
