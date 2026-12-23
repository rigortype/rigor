# frozen_string_literal: true

require_relative "../../../type"
require_relative "../../dynamic_origin"
require_relative "../../range_constant"
require_relative "../../slot_landing"
require_relative "../type_var_shadowing"
require_relative "nested_type_vars"

module Rigor
  module Inference
    module MethodDispatcher
      module RbsDispatch
        # ADR-116 WD14 (#3487, slice M2) — how the RBS tier binds a selected overload's method-level type variables
        # beyond the receiver's: from the block's return type and from the arguments ({.compose_type_vars}, issue #303),
        # and from a `singleton(T)` argument on the block-parameter path ({.compose_singleton_arg_type_vars}, #2828).
        # {.value_classes} is the closed-class reading {EnumerableSum} shares. Of {RbsDispatch} it names
        # {NestedTypeVars} alone, which reads a variable nested inside a parameter's type (#1795).
        # rubocop:disable-next Metrics/ModuleLength
        module TypeVarBinding
          # Shared empty returns for the argument-position type-variable binding (issue #303). The
          # no-candidate answer is by far the common case — every non-generic overload takes it — so it must
          # not allocate.
          EMPTY_TYPE_VARS = {}.freeze
          private_constant :EMPTY_TYPE_VARS
          EMPTY_TYPE_PARAM_NAMES = [].freeze
          private_constant :EMPTY_TYPE_PARAM_NAMES
          NO_BINDING = [nil, nil].freeze
          private_constant :NO_BINDING
          EMPTY_ARGUMENT_NODES = [].freeze
          private_constant :EMPTY_ARGUMENT_NODES

          # The classes {#shared_value_class} admits. Given an argument of the same class, each one's `+`
          # answers that class for every receiver, subclass instances included (`String#+` answers a String;
          # the numeric classes have no instances of a subclass). `class Name < String` is left out, since the
          # `+` it inherits answers a plain String, and so is any class whose `coerce` may make `+` answer a
          # third one.
          CLOSED_VALUE_CLASSES = Set["Integer", "Float", "Rational", "Complex", "String"].freeze
          private_constant :CLOSED_VALUE_CLASSES

          # Both spellings a resolved `RBS::Types::ClassInstance#name` — or a `Nominal#class_name` built
          # from one — may carry for `Range`; core signatures absolutise, but a plugin-contributed one
          # need not.
          RANGE_TYPE_NAMES = ["::Range", "Range"].freeze
          private_constant :RANGE_TYPE_NAMES
          REGROWN_TYPE_NAMES = ["::Array", "Array", "::Set", "Set"].freeze
          private_constant :REGROWN_TYPE_NAMES
          FALSEY_CLASS_NAMES = %w[NilClass FalseClass].freeze
          private_constant :FALSEY_CLASS_NAMES

          # rubocop:disable-next Metrics/ClassLength
          class << self
            # The two method-level type-parameter binding positions, layered in precedence order over the
            # receiver-derived `type_vars`: the block return type first, then the argument positions (which
            # never displace an existing key). See {#compose_arg_type_vars} for the argument envelope.
            #
            # `positional` is `args` less a keyword hash the overload takes as its keywords (#1727). The block-return
            # rule reads every argument, the keyword hash included: a keyword parameter naming the block's variable
            # (`[T] (?default: T) { () -> T } -> T`) is an argument reaching it. The positional binding reads only the
            # arguments that land in positional parameters.
            #
            # `type_vars` is the receiver's map; the names `method_type` declares for itself are read first
            # ({TypeVarShadowing.shadow}, #4027).
            # rubocop:disable Metrics/ParameterLists
            def compose_type_vars(method_type, type_vars, args, positional, block_type, scope, call_node, call_site)
              # rubocop:enable Metrics/ParameterLists
              type_vars = TypeVarShadowing.shadow(method_type, type_vars)
              vars = compose_block_type_vars(method_type, type_vars, block_type, args,
                                             scope: scope, call_node: call_node, call_site: call_site)
              compose_arg_type_vars(method_type, vars, positional, scope: scope, call_node: call_node,
                                                                   call_site: call_site)
            end

            # Issue #2828 — the block-parameter twin of {#compose_arg_type_vars}, for the `singleton(T)` shape alone
            # ({#singleton_param_binding}): `Resolv::DNS#each_resource: [T < Resource] (dns_name, singleton(T))
            # { (T) -> void } -> void` yields the typeclass's instances. A bare `T` parameter stays out of the block
            # path: it binds the argument's own (possibly value-pinned) type, and `each_with_object([])`'s memo
            # would read as the empty tuple the block then appends to.
            def compose_singleton_arg_type_vars(method_type, type_vars, args, environment, scope:, call_node:,
                                                call_site:)
              declared = declared_type_param_names(method_type)
              return type_vars if declared.empty? || args.empty?

              fun = method_type.type
              return type_vars unless fun.respond_to?(:required_positionals)

              bindings = singleton_bindings(method_type, fun, args, declared, type_vars, environment, call_node)
              return type_vars if bindings.empty? || class_factory_argument?(call_node)
              return type_vars unless arg_binding_permitted?(scope, call_node, call_site)

              type_vars.merge(bindings)
            end

            # The class names `type`'s union members widen to, or nil when a member widens to none of
            # {CLOSED_VALUE_CLASSES}.
            def value_classes(type)
              members = type.is_a?(Type::Union) ? type.members : [type]
              classes = members.map { |member| value_class(member) }
              classes.all? ? classes : nil
            end

            private

            # When a block type is supplied, locate the method-level type parameter that the selected
            # overload's block return type references and bind it to `block_type`. The contribution layers
            # on top of the receiver-derived `type_vars` so a method like
            # `def map[U] { (Elem) -> U } -> Array[U]` resolves `Elem` from the receiver and `U` from the
            # block return type at the same call site. Anything outside this exact shape (no block clause,
            # an `untyped` block, a non-variable block return type, a variable not declared in
            # `type_params`) returns the original `type_vars` so fallbacks stay consistent.
            #
            # The block alone does not decide a variable that a parameter's type also names once the call
            # passes an argument. `Enumerable#sum: [U] (?U) { (E) -> U } -> U` adds the block's values to the
            # argument, `Enumerable#inject: [A] (A initial) { (A, E) -> A } -> A` returns the argument for an
            # empty receiver, and `Hash#transform_keys: [K2] (hash[_Key, K2]) { (K) -> K2 } -> Hash[K2, V]`
            # takes a mapping hit's value without yielding. `Dynamic[block_type]` would not do: a `Dynamic`
            # receiver dispatches through its static facet and answers exactly, so a facet that misses the
            # runtime value is wrong one call later (`(h.sum(0.0) { |_k, v| v } / h.size).nan?` read
            # `Integer#nan?`). Nor would joining in the argument as it stands, since
            # `[1, 2].each.sum(0.0) { |x| x }` is `3.0`, which neither side contains. The variable is bound
            # to {#shared_value_class} where both sides have one, and to `Dynamic[top]` otherwise. The key
            # stays in the map either way so {#compose_arg_type_vars} does not bind the variable from the
            # argument alone.
            #
            # A block return spelled as the variable beside falsey arms (`(nil | false | U)`, `U?`) solves the
            # variable from the block's type less those arms ({#strip_falsey_arms}): `filter_map` keeps only
            # the block's truthy values, so a block answering `String | nil` binds `U` to `String`. The strip
            # trusts the declared method to discard those values, so a receiver class whose Ruby source
            # defines the method itself leaves the variable unbound: `def filter_map(&b) = map(&b).compact`
            # under an `include Enumerable[Integer]` declaration keeps `false`, and `Array[true]` would fold
            # `b.last == false` always-falsey on correct code.
            def compose_block_type_vars(method_type, type_vars, block_type, args, scope:, call_node:, call_site:)
              return type_vars if block_type.nil?

              block_var_name = method_type_block_return_variable(method_type)
              return type_vars if block_var_name.nil?

              arms = block_return_falsey_arms(method_type)
              return type_vars if arms.any? && project_redefined?(scope, call_site)

              block_type = strip_falsey_arms(block_type, arms)
              return type_vars.merge(block_var_name => block_type) unless
                argument_reaches_variable?(method_type, block_var_name, args)

              shared = shared_value_class(method_type, block_var_name, args, block_type, call_node)
              bound = shared && arg_binding_permitted?(scope, call_node, call_site) ? shared : Type::Combinator.untyped
              type_vars.merge(block_var_name => bound)
            end

            # Whether an argument the call passes may land in a parameter whose type names `name`, anywhere
            # inside it (`hash[_Key, K2]` names `K2`). The argument count is not matched against the
            # parameter list: a `*splat` argument stands for any number of arguments, and keyword arguments
            # arrive as one more entry in `args` (untrimmed, #1727), so any argument counts as reaching every
            # parameter.
            def argument_reaches_variable?(method_type, name, args)
              return false if args.empty?

              method_type.type.each_param.any? { |param| mentions_variable?(param.type, name) }
            end

            # The one value class that the arguments landing in `name`'s parameters and the block's type all
            # share, or nil to leave the variable `Dynamic[top]`. A class, not a value, because a combining
            # method keeps a class closed and not a value: `[1, 2].each.sum(1) { |x| -x }` is `-2`, which
            # neither `1` nor `-1 | -2` contains. RBS reads `[U] (?U) { (E) -> U } -> U` the same way, as a
            # `U` that covers the argument and the block alike. One class and not a union of several, because
            # `sum` absorbs: over Integers, `sum(0.0)` answers a Float every time, and `Float | Integer` would
            # fire `def.return-type-mismatch` against a declared `-> Float`.
            #
            # The block's type is one typing of its body, so it covers every call only when nothing the block
            # receives depends on the variable ({#block_receives_variable?}). The argument binding's gate
            # applies ({#arg_binding_permitted?}), since this reads the argument. The positions must be static
            # ({#arguments_at_variable}), and every side must widen to a class ({#value_classes}). The block's
            # type is trusted as far as the engine trusts it, so a hash filled through an alias, which reads
            # narrower than it is, binds its narrower class here too.
            def shared_value_class(method_type, name, args, block_type, call_node)
              return nil if block_receives_variable?(method_type.block, name)

              reaching = arguments_at_variable(method_type, name, args, call_node)
              return nil if reaching.nil?

              sides = [*reaching, block_type].map { |type| value_classes(type) }
              return nil unless sides.all?

              classes = sides.flatten(1).uniq
              classes.size == 1 ? Type::Combinator.nominal_of(classes.first) : nil
            end

            # Whether the block's parameters or its `self` name the variable, as `inject`'s accumulator
            # (`{ (A, E) -> A }`) and `produce`'s previous element (`{ (T prev) -> T }`) do. Such a parameter
            # holds the argument on the first call and the block's own result after it, and the pass that
            # typed the block typed it once, as whatever reached it: the RBS probe leaves it untyped, but
            # `IteratorDispatch` hands an Array receiver's `inject` the seed, and a `&:+` block then reads
            # `0.+`, so `[1.5, 2].inject(0, &:+)`, which is `3.5`, would bind `Integer`.
            def block_receives_variable?(block, name)
              return true if block.self_type && mentions_variable?(block.self_type, name)

              block.type.each_param.any? { |param| mentions_variable?(param.type, name) }
            end

            # The arguments that land in a positional parameter whose whole type is `name`, or nil when the
            # call's positions or the signature's shape leave that open. The call must pass plain positional
            # arguments: after a `*splat` that turns out empty, the next argument lands one parameter earlier,
            # and a forwarded `...` or keyword arguments may land anywhere. The signature must name `name` only
            # as a whole leading positional parameter's type, and have no trailing positional parameter at
            # all: the rule was written for leading parameters, and a signature with a trailing one is declined
            # conservatively. The arguments land through {#each_landed} (#3532), so a count that is an arity
            # error declines too.
            def arguments_at_variable(method_type, name, args, call_node)
              return nil unless plain_positional_arguments?(call_node, args.size)

              fun = method_type.type
              return nil unless fun.respond_to?(:trailing_positionals) && fun.trailing_positionals.empty?
              return nil if named_outside_positionals?(fun, name)

              reaching = []
              landed = each_landed(fun, args, call_node) do |param, arg|
                type = param.type
                next unless mentions_variable?(type, name)
                return nil unless type.is_a?(RBS::Types::Variable)

                reaching << arg
              end
              landed && reaching
            end

            def plain_positional_arguments?(call_node, count)
              return false unless call_node.is_a?(Prism::CallNode)

              arguments = call_node.arguments&.arguments || EMPTY_ARGUMENT_NODES
              arguments.size == count && arguments.none? do |argument|
                case argument
                when Prism::SplatNode, Prism::ForwardingArgumentsNode, Prism::KeywordHashNode then true
                else false
                end
              end
            end

            def named_outside_positionals?(fun, name)
              others = [fun.rest_positionals, fun.rest_keywords].compact +
                       fun.required_keywords.values + fun.optional_keywords.values
              others.any? { |param| mentions_variable?(param.type, name) }
            end

            # A literal widens to its value's class, a bounded number to `Integer` or `Float`, and a refinement
            # or a difference to its base's class. Everything else declines: a generic class (`[] + [:a]`
            # concatenates elements rather than keeping either side's), a carrier with no class (a tuple, a
            # hash shape, `Dynamic`), and `nil` or `NilClass`, whose arm would fire
            # `call.possible-nil-receiver` where `Array#max` and `#first` bet on a non-empty receiver.
            def value_class(type)
              case type
              when Type::Nominal then closed_value_class(type.class_name)
              when Type::Constant then closed_value_class(type.value.class.name)
              when Type::IntegerRange then "Integer"
              when Type::FloatRange then "Float"
              when Type::Refined, Type::Difference then value_class(type.base)
              end
            end

            def closed_value_class(class_name)
              name = class_name&.delete_prefix("::")
              CLOSED_VALUE_CLASSES.include?(name) ? name : nil
            end

            # A guard against a pathological or cyclic signature, not a semantic limit: real return types
            # nest a level or two (`Array[Pathname]`, `Hash[Symbol, Array[String]]`).
            RETURN_TYPE_UNWRAP_DEPTH = 8
            private_constant :RETURN_TYPE_UNWRAP_DEPTH

            # A signature nested past {RETURN_TYPE_UNWRAP_DEPTH} counts as naming the variable, which is the
            # untyped answer.
            def mentions_variable?(type, name, depth = 0)
              return true if depth > RETURN_TYPE_UNWRAP_DEPTH
              return type.name == name if type.is_a?(::RBS::Types::Variable)
              return false unless type.respond_to?(:each_type)

              type.each_type.any? { |child| mentions_variable?(child, name, depth + 1) }
            end

            # Issue #303 — bind method-level type parameters from ARGUMENT positions, layering on top of the
            # receiver-derived and block-derived `type_vars` exactly as {#compose_block_type_vars} does, so
            # `Ractor.make_shareable("x")` (`[T] (T) -> T`) answers `"x"` instead of `Dynamic[top]`.
            #
            # Envelope, deliberately the narrowest sound shape:
            #
            # * only a positional parameter (required, optional or trailing) whose declared type is EXACTLY
            #   `RBS::Types::Variable`, bound to the argument Ruby lands in it ({#each_landed}, #3532), plus the
            #   `Range[A]` shape issue #834 admits (see {#range_element_binding}), the class-object shape issue #2828
            #   admits ({#singleton_param_binding}), and a variable nested in any other generic application, which
            #   {NestedTypeVars} reads off the argument's own type arguments (#1795);
            # * only names the SELECTED overload declares in its own `type_params` (a class-level variable
            #   keeps its receiver-derived binding);
            # * an existing key wins, so the receiver and the block return type both outrank an argument;
            # * a `Dynamic[Top]` argument carries no evidence and contributes nothing;
            # * repeated occurrences of one variable union their arguments.
            #
            # See {#arg_binding_permitted?} for why the contribution is gated on the call site.
            def compose_arg_type_vars(method_type, type_vars, args, scope:, call_node:, call_site:)
              bindings = arg_type_var_bindings(method_type, type_vars, args, scope&.environment, call_node)
              return type_vars if bindings.empty?
              return type_vars unless arg_binding_permitted?(scope, call_node, call_site)

              type_vars.merge(bindings)
            end

            # The candidate bindings, computed before the guard so a non-generic overload (the overwhelming
            # majority) never pays for the `scope` probes.
            def arg_type_var_bindings(method_type, type_vars, args, environment = nil, call_node = nil)
              declared = declared_type_param_names(method_type)
              return EMPTY_TYPE_VARS if declared.empty? || args.empty?

              fun = method_type.type
              return EMPTY_TYPE_VARS unless fun.respond_to?(:required_positionals)

              bindings = nil
              unread = nil
              nested = nested_readings(fun, args, declared, type_vars, environment, call_node)
              each_landed(fun, args, call_node) do |param, arg|
                next if nested&.key?(param)

                name, bound = whole_param_binding(method_type, param, arg, declared, type_vars, environment, call_node)
                next (unread ||= []) << param if name.nil?

                bound = Type::Combinator.widen_value_pinned(bound) if upper_bounded?(method_type, name)
                bindings ||= {}
                bindings[name] = bindings.key?(name) ? Type::Combinator.union(bindings[name], bound) : bound
              end
              bindings = with_nested_readings(bindings, nested, fun.return_type, type_vars) if nested
              wholly_read(without_block_shared(bindings, method_type, call_node), fun, unread, nested)
            end

            # The binding of a parameter that names one variable as its whole type: a bare `T` or `Range[A]`
            # ({#param_binding}), or a `singleton(T)` that received no factory-built class.
            def whole_param_binding(method_type, param, arg, declared, type_vars, environment, call_node)
              binding = param_binding(param, arg, declared, type_vars)
              return binding unless binding.first.nil?

              binding = singleton_param_binding(method_type, param, arg, declared, type_vars, environment)
              binding.first && class_factory_argument?(call_node) ? NO_BINDING : binding
            end

            # What each argument landing in a parameter that nests a declared name says of it, keyed by the parameter,
            # or nil when no parameter does.
            def nested_readings(fun, args, declared, type_vars, environment, call_node)
              return nil unless nests_variable?(fun, declared)

              nested = nil
              each_landed(fun, args, call_node) do |param, arg|
                next unless nested_names?(param.type, declared)

                nested ||= {}.compare_by_identity
                nested[param] = NestedTypeVars.read(param.type, arg, declared - type_vars.keys, environment)
              end
              nested
            end

            # Static, so an overload that nests nothing lands its arguments once.
            def nests_variable?(fun, declared)
              fun.required_positionals.any? { |param| nested_names?(param.type, declared) } ||
                fun.optional_positionals.any? { |param| nested_names?(param.type, declared) } ||
                fun.trailing_positionals.any? { |param| nested_names?(param.type, declared) }
            end

            # The bindings less those the block the call passes names inside a larger type: `[T] (Array[T]) { () ->
            # Array[T] } -> Array[T]` may answer what the block gave, and a block given an `Array[T]`, as a parameter or
            # as its `self`, may store into it. A block returning the bare variable binds it before this position runs.
            def without_block_shared(bindings, method_type, call_node)
              block = bindings && method_type.block
              return bindings if block.nil? || (call_node.is_a?(Prism::CallNode) && call_node.block.nil?)

              types = [*block.type.each_param.map(&:type), block.type.return_type, block.self_type].compact
              bindings.reject do |name, _bound|
                types.any? { |type| !type.is_a?(RBS::Types::Variable) && mentions_variable?(type, name) }
              end
            end

            # Whether a declared name occurs inside `type` in a shape only {NestedTypeVars} reads.
            def nested_names?(type, declared)
              declared.any? { |name| mentions_variable?(type, name) && !read_shape?(type, name) }
            end

            # The bare bindings joined with what the nested positions say of the same names. A name the readings
            # conflict on is dropped, and degrades as an unbound one does.
            #
            # So is a name that would put a union into the answer ({#one_class?}, {#joins_same_class?}). A rule reads
            # each member of a union, and nothing narrows an element after `compact!` or for one key: `(strs + [maybe])`
            # drew a possible nil after `compact!`, and `defaults.reverse_merge(size: 1)[:name]` an argument mismatch.
            # A `Dynamic[top]` arm quiets neither.
            #
            # A name keeps a `Dynamic[top]` arm beside what the arguments state wherever a later store would not re-grow
            # it. A store re-grows an `Array` or a `Set` a variable holds (#2361), and nothing else: not a `Hash`
            # (#4159: `opts = { a: 1 }.reverse_merge(b: 2); opts[:c] = "x"` would read `opts[:c]` as an Integer), not
            # another generic class, and not a container inside a container (`(rows + more).first[:id] = 1`).
            def with_nested_readings(bindings, nested, return_type, type_vars)
              joined = bindings ? bindings.dup : {}
              nested.values.flat_map(&:keys).uniq.each do |name|
                readings = nested.values.flat_map { |read| read.fetch(name, []) }
                readings += [NestedTypeVars::Reading.new(type: joined[name], exact: false)] if joined.key?(name)
                solved = NestedTypeVars.solve(readings)
                solved &&= Type::Combinator.widen_value_pinned(solved)
                unless solved && one_class?(solved) && joins_same_class?(return_type, name, solved, type_vars)
                  next joined.delete(name)
                end

                joined[name] = storable(solved, return_type, name)
              end
              joined
            end

            # `solved`, with the `Dynamic[top]` arm unless a store re-grows every place the answer holds it.
            def storable(solved, return_type, name)
              return solved if holds_nothing?(solved) && regrown_everywhere?(return_type, name)

              Type::Combinator.union(solved, DynamicOrigin.untyped(DynamicOrigin::WITHHELD_MUTATION_FLOOR))
            end

            # Whether `type`, widened, is one class, and neither `nil` nor `false`, which a caller filters out.
            def one_class?(type)
              case type
              when Type::Union then false
              when Type::Constant then !type.value.nil?
              when Type::Nominal then !FALSEY_CLASS_NAMES.include?(type.class_name.delete_prefix("::"))
              else true
              end
            end

            # Whether every union `type` spells the variable in (`Array[E | U]`) joins it only with variables the
            # receiver binds to the same class. An optional passes: its `nil` is the signature's own. An alias may
            # spell a union this does not see, so one that names the variable answers false.
            def joins_same_class?(type, name, solved, type_vars)
              return true if !mentions_variable?(type, name) || type.is_a?(RBS::Types::Variable)

              case type
              when RBS::Types::Alias then false
              when RBS::Types::Union then type.types.all? { |arm| same_class_variable?(arm, name, solved, type_vars) }
              else type.each_type.all? { |child| joins_same_class?(child, name, solved, type_vars) }
              end
            end

            def same_class_variable?(type, name, solved, type_vars)
              return false unless type.is_a?(RBS::Types::Variable)
              return true if type.name == name

              bound = type_vars[type.name]
              !bound.nil? && Type::Combinator.widen_value_pinned(bound) == solved
            end

            # Whether `type` states nothing about a value reached through it: a class without type arguments. Every
            # other carrier may hold a type a store contradicts (a tuple, a shape, an applied class, a `Data`
            # instance's members), so it keeps the arm.
            def holds_nothing?(type)
              type.is_a?(Type::Nominal) && type.type_args.empty?
            end

            # Whether every place `type` names the variable is the value the method answers or an element of an `Array`
            # or a `Set` that is that value, or one of its union arms, optional or tuple slots.
            def regrown_everywhere?(type, name)
              return true if !mentions_variable?(type, name) || type.is_a?(RBS::Types::Variable)

              case type
              when RBS::Types::Optional, RBS::Types::Union, RBS::Types::Tuple
                type.each_type.all? { |child| regrown_everywhere?(child, name) }
              when RBS::Types::ClassInstance
                REGROWN_TYPE_NAMES.include?(type.name.to_s) && type.args.all? { |arg| element_of?(arg, name) }
              else false
              end
            end

            # An element spelled as the variable, or as a union or an optional of it (`Array[E | U]`).
            def element_of?(type, name)
              return true if !mentions_variable?(type, name) || type.is_a?(RBS::Types::Variable)

              (type.is_a?(RBS::Types::Union) || type.is_a?(RBS::Types::Optional)) &&
                type.each_type.all? { |arm| element_of?(arm, name) }
            end

            # The bindings whose variable every parameter naming it was read for (#3532, review round 1). A variable
            # the overload also names where the binder reads nothing would be bound from part of what flows into
            # it: `[T] (*T, T) -> T` called as `pick_last(:a, "s")` may return `:a`, and binding `T` to `"s"` reported
            # `to_proc` as undefined on it. So a variable is dropped, and degrades as an unbound one does, when the
            # overload names it
            #
            # * in a rest positional, a keyword or a keyword rest ({#named_outside_positionals?});
            # * nested in a positional ({#nested_names?}) that no argument lands in, or whose argument does not state
            #   it: `[T] (Array[T], T)` called with an untyped first argument (`nested`, the names read per parameter);
            # * in a positional an argument landed in and bound nothing from (`unread`): a `Dynamic[top]` argument,
            #   a `Range` that names no element, a class object the bound does not admit, a class built by a
            #   factory call ({#class_factory_argument?}), and on the block-parameter path, which reads
            #   `singleton(T)` alone, any argument of a bare `T`.
            #
            # A positional no argument lands in (an unfilled optional) of a shape the binder reads does not drop the
            # variable: `[T] (T, ?T) -> T` called with one argument binds it.
            def wholly_read(bindings, fun, unread, nested = nil)
              return EMPTY_TYPE_VARS if bindings.nil?

              bindings.delete_if { |name, _bound| partly_read?(fun, name, unread, nested) }
            end

            def partly_read?(fun, name, unread, nested)
              return true if named_outside_positionals?(fun, name)
              return true if unread&.any? { |param| names_variable?(param.type, name) }

              [fun.required_positionals, fun.optional_positionals, fun.trailing_positionals].any? do |params|
                params.any? do |param|
                  names_variable?(param.type, name) && !read_shape?(param.type, name) && !nested&.dig(param, name)
                end
              end
            end

            # Whether `type` names the variable: anywhere inside it, or as the `singleton(T)` RBS parses as a class
            # singleton named `T` ({#singleton_variable_name}), which {#mentions_variable?} does not see.
            def names_variable?(type, name)
              singleton_of?(type, name) || mentions_variable?(type, name)
            end

            def singleton_of?(type, name)
              type.is_a?(RBS::Types::ClassSingleton) && type.name.namespace.empty? && type.name.name == name
            end

            # Whether a positional of this type is one a binder reads `name` from: `singleton(T)`, a bare `T`, or
            # the `Range[T]` of {#range_element_binding}.
            def read_shape?(type, name)
              return true if singleton_of?(type, name)
              return type.name == name if type.is_a?(RBS::Types::Variable)

              type.is_a?(RBS::Types::ClassInstance) && RANGE_TYPE_NAMES.include?(type.name.to_s) &&
                type.args.size == 1 && type.args.first.is_a?(RBS::Types::Variable) && type.args.first.name == name
            end

            # ADR-116 WD15 (#3532) — yields each positional parameter of `fun` with the argument Ruby lands in it,
            # as {SlotLanding.fixed} answers for a method call (strict). A parameter no argument lands in (an optional
            # the count does not reach) is not yielded, and neither is the rest: what it collects binds nothing.
            #
            # Answers nil, yielding nothing, when the landing is not stated: a count that is an arity error, or a
            # call whose count the argument list does not state ({#open_count?}). The caller then binds nothing, which
            # leaves each variable at its `Dynamic[top]` floor.
            def each_landed(fun, args, call_node)
              return nil if open_count?(call_node, args.size)

              required = fun.required_positionals
              optional = fun.optional_positionals
              trailing = fun.trailing_positionals
              slots, = SlotLanding.fixed(args.size, required.size, optional.size, !fun.rest_positionals.nil?,
                                         trailing.size, strict: true)
              return nil if slots.nil?

              leading = required.size + optional.size
              slots.each_with_index do |index, slot|
                next if index == SlotLanding::ABSENT

                param = if slot < required.size then required[slot]
                        elsif slot < leading then optional[slot - required.size]
                        else
                          trailing[slot - leading]
                        end
                yield param, args[index]
              end
            end

            # Whether the call passes a number of positional values its argument list does not state: a `*splat` or
            # a forwarded `...` stands for any number of them, and a keyword hash made only of `**splat`s that the
            # overload reads positionally (`count` still counts it; {KeywordArguments.positional} trims one the
            # overload takes as keywords) is one more value or none (`f(1, **{})` passes one argument). A dispatch
            # with no call node states its count in `args`.
            def open_count?(call_node, count)
              return false unless call_node.is_a?(Prism::CallNode)

              arguments = call_node.arguments&.arguments
              return false if arguments.nil?
              return true if arguments.any? { |a| a.is_a?(Prism::SplatNode) || a.is_a?(Prism::ForwardingArgumentsNode) }

              last = arguments.last
              last.is_a?(Prism::KeywordHashNode) && arguments.size == count &&
                last.elements.all?(Prism::AssocSplatNode)
            end

            # Issue #1347 — a variable that declares an upper bound (`[T < X]`) binds the argument widened off its
            # value-pinned members. The bound constrains a class, and `Rational#*: [T < Numeric](T) -> T` returns a
            # value of the argument's class, not the argument, so `r * 0.5` read the literal `0.5`. An unbounded
            # variable keeps the literal (`Ractor.make_shareable("x")` is `"x"`); a bounded identity return
            # (`String#setbyte`) gives its literal up. Any bound counts: `upper_bound` answers only a class, singleton
            # or interface bound, so an alias, union, intersection or optional bound is read through
            # `upper_bound_type` where the rbs version has it.
            def upper_bounded?(method_type, name)
              method_type.type_params.any? do |type_param|
                type_param.name == name &&
                  (type_param.respond_to?(:upper_bound_type) ? type_param.upper_bound_type : type_param.upper_bound)
              end
            end

            # The `(variable name, bound type)` a positional parameter contributes, or {NO_BINDING} when it
            # contributes none. The bare-variable shape is tried first because it is the overwhelmingly
            # common one; the `Range[A]` shape is reached only when the parameter is not a bare variable.
            def param_binding(param, arg, declared, type_vars)
              name = variable_param_name(param, declared, type_vars)
              unless name.nil?
                return NO_BINDING if no_static_evidence?(arg)

                return [name, arg]
              end

              range_element_binding(param, arg, declared, type_vars)
            end

            # Issue #2828 — a positional parameter spelled `singleton(T)` for a method-level variable `T` binds `T`
            # to the instance type of the class object the call passes: `Resolv::DNS#getresources: [T < Resource]
            # (dns_name, singleton(T)) -> Array[T]` answers `Array[Resolv::DNS::Resource::IN::MX]` for an
            # `IN::MX` argument. A union of class objects binds the union of their instances, as a bare `T` binds
            # its argument union. Every other argument — `Dynamic`, an instance, a union with a non-class member —
            # binds nothing, and neither does a class the declared upper bound does not provably admit: an
            # interface, alias or other non-class bound, or a class the environment cannot order below the bound.
            def singleton_param_binding(method_type, param, arg, declared, type_vars, environment)
              name = singleton_variable_name(param, declared, type_vars)
              return NO_BINDING if name.nil?

              members = arg.is_a?(Type::Union) ? arg.members : [arg]
              return NO_BINDING unless members.all?(Type::Singleton)

              within = members.all? { |member| within_upper_bound?(method_type, name, member, environment) }
              return NO_BINDING unless within

              instances = members.map { |member| Type::Combinator.nominal_of(member.class_name) }
              [name, instances.size == 1 ? instances.first : Type::Combinator.union(*instances)]
            end

            # RBS parses `singleton(T)` as a class singleton whose type name is the bare, unqualified `T`; the
            # parameter names a variable when that name is one the overload declares and has not yet bound.
            def singleton_variable_name(param, declared, type_vars)
              declared_type = param.type
              return nil unless declared_type.is_a?(RBS::Types::ClassSingleton)

              type_name = declared_type.name
              return nil unless type_name.namespace.empty?

              name = type_name.name
              return nil unless declared.include?(name)
              return nil if type_vars.key?(name)

              name
            end

            # Whether the call passes, as any positional argument, a class built by `Class.new`, `Struct.new` or
            # `Data.define` with a block. The engine types `Class.new(Widget) { def extra = 1 }` as `singleton(Widget)`,
            # so binding `T` from it would read the instance as a plain `Widget` and report `extra` as undefined. The
            # argument node is visible here; a local the class was assigned to is not, and still binds.
            def class_factory_argument?(call_node)
              arguments = call_node.respond_to?(:arguments) ? call_node.arguments&.arguments : nil
              return false if arguments.nil?

              arguments.any? { |argument| class_factory_call?(argument) }
            end

            CLASS_FACTORIES = { new: %w[Class Struct].freeze, define: %w[Data].freeze }.freeze
            private_constant :CLASS_FACTORIES

            def class_factory_call?(node)
              return false unless node.is_a?(Prism::CallNode) && node.block.is_a?(Prism::BlockNode)

              receivers = CLASS_FACTORIES[node.name]
              return false if receivers.nil?

              receiver = node.receiver
              name = case receiver
                     when Prism::ConstantReadNode then receiver.name.to_s
                     when Prism::ConstantPathNode then receiver.parent.nil? ? receiver.name.to_s : nil
                     end
              receivers.include?(name)
            end

            def within_upper_bound?(method_type, name, singleton, environment)
              type_param = method_type.type_params.find { |tp| tp.name == name }
              bound = type_param.respond_to?(:upper_bound_type) ? type_param.upper_bound_type : type_param.upper_bound
              return true if bound.nil?
              return false unless bound.is_a?(RBS::Types::ClassInstance) && environment

              %i[equal subclass].include?(environment.class_ordering(singleton.class_name, bound.name.to_s))
            end

            def declared_type_param_names(method_type)
              params = method_type.respond_to?(:type_params) ? method_type.type_params : nil
              return EMPTY_TYPE_PARAM_NAMES if params.nil? || params.empty?

              params.map(&:name)
            end

            # The parameter's binding name when it is spelled as a bare method-level type variable that is
            # still unbound; nil for every other shape.
            def variable_param_name(param, declared, type_vars)
              declared_type = param.type
              return nil unless declared_type.is_a?(RBS::Types::Variable)

              name = declared_type.name
              return nil unless declared.include?(name)
              return nil if type_vars.key?(name)

              name
            end

            # Issues #834 / #862 — the one container position the envelope admits: a `Range[A]` parameter
            # against a Range argument that names its own element. `Comparable#clamp: [A] (Range[A]) ->
            # (self | A)` otherwise leaves `A` unbound and `i.clamp(1..9)` answers `Dynamic[top] | Integer`,
            # even though the argument names the element outright. It stays Range-only because the
            # justification does not generalise: a Range is immutable and its element type is fixed at
            # construction, so the endpoints of a literal name it, which no other container's literal does.
            # Every other container goes through {NestedTypeVars}, which reads type arguments and no value.
            def range_element_binding(param, arg, declared, type_vars)
              declared_type = param.type
              return NO_BINDING unless declared_type.is_a?(RBS::Types::ClassInstance)
              return NO_BINDING unless RANGE_TYPE_NAMES.include?(declared_type.name.to_s)
              return NO_BINDING unless declared_type.args.size == 1

              element = declared_type.args.first
              return NO_BINDING unless element.is_a?(RBS::Types::Variable)
              return NO_BINDING unless declared.include?(element.name)
              return NO_BINDING if type_vars.key?(element.name)

              bound = range_argument_element(arg)
              bound.nil? ? NO_BINDING : [element.name, bound]
            end

            # The element a Range argument names, or nil when it names none.
            #
            # Two carriers qualify. A `Constant<Range>` contributes its endpoints lifted to their classes
            # ({RangeConstant.element_type}), not the two values, so `clamp(1..9)` answers `Integer` rather
            # than a `1 | 9` the runtime contradicts for every receiver already inside the bracket. A
            # `Nominal[Range, [T]]` (issue #862 — `1..ARGV.size` has no literal endpoint to read, so
            # `ExpressionTyper` hands back the nominal carrier) contributes `T` itself.
            #
            # A nominal carrier qualifies only when `T` is a Nominal or a union of Nominals. `untyped`, a
            # `Dynamic`, or a still-unbound type variable would launder an unknown into the result — the
            # caller's `self | A` would read as `self | unknown` while claiming to be inferred — so those
            # keep degrading as an unbound variable does.
            def range_argument_element(arg)
              return RangeConstant.element_type(arg) unless arg.is_a?(Type::Nominal)
              return nil unless RANGE_TYPE_NAMES.include?(arg.class_name)
              return nil unless arg.type_args.size == 1

              element = arg.type_args.first
              nominal_only?(element) ? element : nil
            end

            def nominal_only?(type)
              case type
              when Type::Nominal then true
              when Type::Union then type.members.all?(Type::Nominal)
              else false
              end
            end

            # `Dynamic[top]` is the engine's "we could not tell" answer, so binding a variable to it would
            # dress up an absence of evidence as an inference. The variable stays unbound and degrades as it
            # did before, which is the same value anyway.
            def no_static_evidence?(arg)
              Type::Combinator.untyped?(arg)
            end

            # Issue #303 — the FP guard on the argument-position binding.
            #
            # Binding an argument makes the RESULT precise, which turns a benign mis-resolution into a
            # confidently wrong type. The shape that matters is a user method shadowing the RBS method this
            # dispatch resolved: `spec/integration/fixtures/kernel_functions.rb`'s `def p(node)` self-send
            # resolves through `Kernel#p: [T] (T) -> T`, and binding `T` would type `p(1)` as `1` when the
            # real method returns a String.
            #
            # Two gates, cheapest first.
            #
            # 1. `scope` && `call_node` present, the same evidence surface {#record_void_recovery} reads.
            #    DIAGNOSED, not assumed: that fixture's `p(1)` reaches here through
            #    `UserClassFallback.try_dispatch`, which dispatches with `scope: nil, call_node:
            #    nil` — so the presence gate alone already declines every call routed through the Object /
            #    Kernel ancestor fallback, the path a class with no RBS of its own always takes.
            # 2. The explicit redefinition probe, in the shape `KernelDispatch#user_redefined?` established.
            #    The presence gate does NOT cover the direct-dispatch spelling of the same hazard — a
            #    top-level `def p(x)` called from the top level resolves `Nominal[Object]` DIRECTLY, with
            #    scope and call node both live — so a discovered top-level def, or a discovered method on the
            #    resolved class itself, declines too. Over-wide by construction (a project class that also
            #    has RBS declines for its own self-sends, losing precision it could have kept), and
            #    deliberately so: the cost is a `Dynamic[top]` that was already there.
            def arg_binding_permitted?(scope, call_node, call_site)
              return false if scope.nil? || call_node.nil?

              class_name, method_name, kind = call_site
              return false if method_name.nil?
              return false if scope.top_level_def_for(method_name)

              !scope.discovered_method?(class_name, method_name, kind)
            end

            def method_type_block_return_variable(method_type)
              return_variable = block_return_variable(method_type)
              return nil if return_variable.nil?

              params = method_type.respond_to?(:type_params) ? method_type.type_params : []
              return nil if params.nil?
              return nil unless params.any? { |tp| tp.name == return_variable.name }

              return_variable.name
            end

            def block_return_variable(method_type)
              return_type = block_return_type(method_type)
              return return_type if return_type.is_a?(RBS::Types::Variable)

              falsey_armed_variable(return_type)&.first
            end

            def block_return_type(method_type)
              block = method_type.respond_to?(:block) ? method_type.block : nil
              return nil if block.nil?

              fun = block.type
              fun.respond_to?(:return_type) ? fun.return_type : nil
            end

            # The falsey arms ({#falsey_armed_variable}) the block's declared return spells beside its variable;
            # empty for a bare variable.
            def block_return_falsey_arms(method_type)
              falsey_armed_variable(block_return_type(method_type))&.last || EMPTY_FALSEY_ARMS
            end

            EMPTY_FALSEY_ARMS = [].freeze
            private_constant :EMPTY_FALSEY_ARMS

            # A block return that is one type variable beside `nil` and/or `false` and nothing else —
            # `Enumerable#filter_map`'s `(nil | false | U)`, or `U?` — as `[variable, arms]`, the arms a subset
            # of `[:nil, :false]`. Anything else, `bool` among them, is nil: a block return must only lose
            # values the method itself discards, and a `false`-only arm has no carrier that removes `false`
            # alone from a `Dynamic` block type, so it declines too.
            def falsey_armed_variable(return_type)
              members =
                case return_type
                when RBS::Types::Optional then [return_type.type, RBS::Types::Bases::Nil.new(location: nil)]
                when RBS::Types::Union then return_type.types
                else return nil
                end
              variables, arms = members.partition { |member| member.is_a?(RBS::Types::Variable) }
              return nil unless variables.size == 1

              arm_names = arms.map { |arm| falsey_arm_name(arm) }
              return nil if arm_names.include?(nil) || !arm_names.include?(:nil)

              [variables.first, arm_names.uniq]
            end

            def falsey_arm_name(arm)
              case arm
              when RBS::Types::Bases::Nil then :nil
              when RBS::Types::Literal then arm.literal == false ? :false : nil # rubocop:disable Lint/BooleanSymbol
              end
            end

            # Whether the receiver class's Ruby source defines the dispatched method, the probe
            # {#arg_binding_permitted?} also reads. Without a scope there is no discovery to consult.
            def project_redefined?(scope, call_site)
              return false if scope.nil?

              class_name, method_name, kind = call_site
              return false if method_name.nil?

              scope.discovered_method?(class_name, method_name, kind)
            end

            # The block's type less the falsey values the declared return spells beside the variable: its
            # truthy fragment for `nil | false`, its non-nil fragment for `nil` alone. A `Dynamic` block type
            # passes through unchanged, so an untyped block still binds `Dynamic[top]`. A block that answers
            # only the stripped values binds `bot`, so `filter_map { nil }` is `Array[bot]`: an Array that
            # holds no element.
            def strip_falsey_arms(block_type, arms)
              return block_type if arms.empty?
              return Narrowing.narrow_truthy(block_type) if arms.include?(:false) # rubocop:disable Lint/BooleanSymbol

              Narrowing.narrow_non_nil(block_type)
            end

            def singleton_bindings(method_type, fun, args, declared, type_vars, environment, call_node = nil)
              bindings = nil
              unread = nil
              each_landed(fun, args, call_node) do |param, arg|
                name, bound = singleton_param_binding(method_type, param, arg, declared, type_vars, environment)
                next (unread ||= []) << param if name.nil?

                bindings ||= {}
                bindings[name] = bindings.key?(name) ? Type::Combinator.union(bindings[name], bound) : bound
              end
              wholly_read(bindings, fun, unread)
            end
          end
        end
      end
    end
  end
end
