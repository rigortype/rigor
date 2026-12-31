# frozen_string_literal: true

require "rbs"
require_relative "../../type"
require_relative "../../rbs_extended"
require_relative "param_overlap"
require_relative "overload_reach/argument_lists"
require_relative "overload_reach/arms"
require_relative "overload_reach/call_shape"
require_relative "overload_reach/coverage"
require_relative "overload_reach/pinned_parameter"
require_relative "overload_reach/priors"
require_relative "overload_reach/reached"

module Rigor
  module Inference
    module MethodDispatcher
      # ADR-140 WD2 (#3790, slice S2) — the one walk over a method's overloads. {.reach} answers a frozen {Reached}:
      # every arm some value of the arguments may take, which {Reached} turns into WD3's two answers.
      #
      # The steps, in order:
      #
      # 1. {CallShape} keeps the overloads the call's arity, block and keywords admit.
      # 2. {Arms} merges the ties: overloads one declaration spells with identical parameters.
      # 3. {ArgumentLists} spells a union argument, or a `Dynamic`'s union facet, out as argument lists.
      # 4. For each list, the arms are read in declared order through {ParamOverlap}; each one not proven `:none` is
      #    reached, and the first proven `:all` ends the walk.
      # 5. {Priors} drops what a named row says to drop, except from a list read whole.
      #
      # Position decides nothing else: an arm is left out only by a proof or by a {Priors} row.
      #
      # The block-parameter probe calls it for a call with neither a keyword hash nor a splat, only to withhold what its
      # selection bound (slice S2); the return path calls it from S3 and the rest from S7.
      module OverloadReach
        # What a call site knows beside the declaration and its arguments. `self_type`, `instance_type` and
        # `type_vars` are the receiver substitution of the return path, whichever path asks (WD2).
        # `block_given` is whether the call engages a block. `keywords_last` says the last argument is the call's
        # keyword hash, and `splats` holds the indices of its splat arguments, or nil. `source_definers` is
        # {ParamOverlap::Context}'s reader ({SourceDefiners}), or nil.
        Call = Data.define(:environment, :self_type, :instance_type, :type_vars, :block_given, :keywords_last, :splats,
                           :source_definers) do
          def oracle_context
            ParamOverlap::Context.new(environment.rbs_loader, self_type, instance_type, type_vars, source_definers)
          end
        end

        # What the walk reads for every pair: the oracle's context, the method's `rigor:v1:param:` overrides and the
        # {Call}.
        Reading = Data.define(:context, :overrides, :call)

        # One arm one argument list reaches. `unevidenced` is {Priors}' P1 mark. `bindings` holds, for each way the arm
        # may bind the list, the verdicts of each argument's reads, which {Coverage} asks about.
        Step = Data.define(:arm, :verdict, :unevidenced, :bindings)

        module_function

        # @param definition — the method's `RBS::Definition::Method`
        # @param args — the argument types, in call order
        # @param call — the {Call}
        # @return the {Reached}
        def reach(definition, args, call)
          overrides = RbsExtended.param_type_override_map(definition, environment: call.environment)
          reading = Reading.new(call.oracle_context, overrides, call)
          arms = Arms.merged(CallShape.admitted(definition.defs, args, call), overrides)
          lists = ArgumentLists.of(args)
          walks = lists.map { |list| walk(arms, list, reading) }
          sole = definition.defs.first.type if definition.defs.size == 1
          complete = lists.zip(walks).all? { |list, steps| Coverage.proven?(list, steps) }
          Reached.of(arms, lists.zip(walks), sole, args, complete)
        end

        # The one overload a call with a block and no arguments reaches, read without building a {Reached}; nil where
        # only {.reach} can say. Most block calls are of this kind (`xs.each { |x| }`).
        def sole_without_arguments(definition) = CallShape.sole_engaging(definition.defs)

        # The {Step}s one argument list takes, in declared order.
        def walk(arms, list, reading)
          bottom = list.any? { |element| element.given.is_a?(Type::Bot) }
          steps = []
          arms.each do |arm|
            step = step(arm, list, reading)
            next if step.verdict == :none

            steps << step
            # P3 picks among every arm, as the affinity order it keeps does, so a `bot` argument has no cut.
            break if step.verdict == :all && !bottom
          end
          # A list read whole stands for many, and a prior speaks for one of them: what it drops here, another keeps.
          return steps if list.any?(&:whole?)

          steps = Priors.drop_unevidenced(steps)
          bottom ? Priors.bottom_pick(steps, reading.call) : steps
        end

        # What one arm answers for one list. A certain shape has one binding. One {CallShape} could not state for
        # certain proves nothing but `:none`, and that only when every binding is.
        def step(arm, list, reading)
          bound = arm.shape.bindings.filter_map { |params| binding_step(arm, params, list, reading) }
          return Step.new(arm, :none, false, []) if bound.empty?

          verdict = arm.shape.certain ? bound.first.verdict : :unknown
          Step.new(arm, verdict, bound.all?(&:unevidenced), bound.flat_map(&:bindings))
        end

        # WD2's fold over one binding: the weakest of the pairs, `:all` with none; nil when it is `:none`.
        def binding_step(arm, params, list, reading)
          pairs = params.zip(list).map { |param, element| [param, element.reads] }
          found = pairs.map { |param, reads| reads.map { |read| pair_verdict(param, read, arm, reading) } }
          verdict = found.map { |verdicts| whole_verdict(verdicts) }.min_by { |pair| strength(pair) } || :all
          return if verdict == :none

          unevidenced = pairs.zip(found).any? do |(param, reads), verdicts|
            verdicts == [:unknown] && Priors.unevidenced?(param, reads.first, reading)
          end
          Step.new(arm, verdict, unevidenced, [found])
        end

        # WD1's verdict for an argument read whole, from its members' verdicts.
        def whole_verdict(verdicts)
          return verdicts.first if verdicts.uniq.size == 1

          verdicts.include?(:unknown) ? :unknown : :part
        end

        def pair_verdict(param, read, arm, reading)
          override = reading.overrides[param.name]
          return ParamOverlap.carrier_verdict(override, read) if override

          type_params = arm.type_params
          verdict = ParamOverlap.verdict(param.type, read, reading.context, type_params, arm.overloads.first)
          return verdict unless verdict == :part

          # `rand(n)`: an Integer is part of `(?0)` only for one value, so the reach is no proof of an overlap a plain
          # union may rest on (ADR-140 § "Consequences").
          PinnedParameter.value_dependent?(param.type, read, reading.context, type_params) ? :unknown : :part
        end

        def strength(verdict) = ParamOverlap::VERDICTS.index(verdict)

        private_class_method :walk, :step, :binding_step, :whole_verdict, :pair_verdict, :strength
      end
    end
  end
end
