# frozen_string_literal: true

require_relative "../../../type"
require_relative "../keyword_arguments"

module Rigor
  module Inference
    module MethodDispatcher
      module OverloadReach
        # ADR-140 WD2 (#3790) — the walk's filter by call shape: arity, block engagement and keywords, the same for the
        # return path and the block probe.
        #
        # An overload is left out only where Ruby would refuse the call's shape, or where the call's block decides:
        # a call without a block skips an overload that requires one, and a call with a block takes the overloads that
        # declare one. Where no overload the arity and keywords admit declares a block, Ruby ignores the block, and so
        # does the filter.
        #
        # What a keyword hash or a splat binds is slice S7's (#1869, #3721). Until then an overload that could take the
        # call's count and keys is kept with a shape that is not `certain`, so the walk never proves `:all` for it.
        module CallShape
          # How an overload binds the call: each of `bindings` is one list of parameters, matched by index with the
          # arguments the walk reads. `certain` is false where the call or the overload does not state the binding.
          Shape = Data.define(:bindings, :certain)

          UNREAD = Shape.new([[].freeze].freeze, false)

          module_function

          # The `[type_def, shape]` pairs of the overloads the call's shape admits, in declared order.
          def admitted(defs, args, call)
            fitting = defs.filter_map do |type_def|
              shape = shape(type_def.type.type, args, call)
              [type_def, shape] if shape
            end
            return fitting.reject { |type_def, _| type_def.type.block&.required } unless call.block_given

            engaging = fitting.select { |type_def, _| type_def.type.block }
            engaging.empty? ? fitting : engaging
          end

          # The one overload that declares a block and takes no arguments, for a call with a block and no arguments.
          # Nil when none or several do. The walk proves such an overload `:all`: it has no pair to read. A `(?)`
          # parameter list cannot declare a block.
          def sole_engaging(defs)
            sole = nil
            defs.each do |type_def|
              method_type = type_def.type
              next unless method_type.block

              fun = method_type.type
              next unless fun.required_positionals.empty? && fun.trailing_positionals.empty? &&
                          fun.required_keywords.empty?
              return nil if sole

              sole = method_type
            end
            sole
          end

          # The {Shape} of one overload, or nil when it cannot take the call.
          def shape(fun, args, call)
            return UNREAD unless fun.respond_to?(:required_positionals)

            hash = args.last if call.keywords_last
            counts = positional_counts(fun, args, hash, call.splats)
            return nil if counts.nil?

            if call.splats
              # Some count of splatted elements fits unless the other arguments overfill the parameters.
              return overfilled?(fun, counts.min - call.splats.size) ? nil : UNREAD
            end

            bindings = counts.filter_map { |count| binding(fun, count) }
            bindings.empty? ? nil : Shape.new(bindings, hash.nil?)
          end

          # How many positional arguments the call may pass to `fun`, each splat counted as one, or nil when its
          # keywords do not fit. An overload that declares no keywords reads the hash as one more positional, or as
          # none where the hash may be empty (`**opts`).
          def positional_counts(fun, args, hash, splats)
            if hash.nil?
              # A splatted array's last element may be passed as keywords.
              return fun.required_keywords.empty? || splats ? [args.size] : nil
            end
            return keys_fit?(fun, hash) ? [args.size - 1] : nil if KeywordArguments.declares?(fun)

            maybe_empty?(hash) ? [args.size, args.size - 1] : [args.size]
          end

          # Whether the hash may carry every keyword `fun` requires and none it does not take. Only a known shape
          # refutes either.
          def keys_fit?(fun, hash)
            return true unless hash.is_a?(Type::HashShape)

            fun.required_keywords.each_key.all? { |name| hash.pairs.key?(name) || hash.open? } &&
              (!fun.rest_keywords.nil? || hash.pairs.each_key.all? do |name|
                fun.required_keywords.key?(name) || fun.optional_keywords.key?(name) || hash.optional_key?(name)
              end)
          end

          def maybe_empty?(hash)
            !hash.is_a?(Type::HashShape) || hash.pairs.each_key.all? { |name| hash.optional_key?(name) }
          end

          # The parameter each of `count` arguments lands in, or nil when `fun`'s arity refuses the count.
          def binding(fun, count)
            minimum = fun.required_positionals.size + fun.trailing_positionals.size
            return nil if count < minimum || overfilled?(fun, count)

            Array.new(count) { |index| KeywordArguments.positional_param_at(fun, count, index) }
          end

          def overfilled?(fun, count)
            fun.rest_positionals.nil? &&
              count > fun.required_positionals.size + fun.optional_positionals.size + fun.trailing_positionals.size
          end

          private_class_method :shape, :positional_counts, :keys_fit?, :maybe_empty?, :binding, :overfilled?
        end
      end
    end
  end
end
