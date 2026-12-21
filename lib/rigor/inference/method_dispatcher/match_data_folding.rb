# frozen_string_literal: true

require_relative "../../type"
require_relative "regexp_folding"

module Rigor
  module Inference
    module MethodDispatcher
      # Issue #1381 — slice reads of the proven `$~`. On a proven-match edge the flow engine narrows `$~` to
      # `MatchData` and each unconditional group's `$N` to `String` (see `RegexMatch.regex_match_predicate_scopes`).
      # The Integer overload of RBS `MatchData#[]` already reads `String`, but the Range and `(start, length)`
      # overloads and `values_at` read `Array[String?]`, and destructuring that binds every slot `String?`.
      # This tier answers those reads with a Tuple, one slot per group, using the rule
      # {RegexpFolding.fold_last_match_group} applies to `Regexp.last_match(N)`: `String` when `$N` is bound,
      # `nil` when no match ever sets the group (inside a negative lookaround, #1476), `String?` when it is not
      # (an optional or alternation-reachable group is nil on a successful match).
      # Index 0 is the whole match, always a `String`.
      #
      # Supported, all with compile-time constant Integer arguments:
      #
      # * `$~[a..b]` / `$~[a...b]`
      # * `$~[start, length]`
      # * `$~.values_at(i, j, ...)`
      #
      # The receiver must be the `$~` read itself or a no-argument `Regexp.last_match`: a local MatchData carries
      # no group facts, and the scope's `$N` describe only the frame's current match.
      #
      # The scope does not record the regex's group count, and a slice past the last group is shorter than the
      # range asked for (`$~[1..3]` on a one-group match is `["x"]`) while `values_at` pads with nil. The highest
      # bound `$K` is a lower bound on the count — `Scope#join_bindings` keeps a key only when both sides bind
      # it — so every index must be at most K. Declines (RBS answers) when:
      #
      # - `$~` is not proven non-nil, or no scope is threaded through,
      # - no `$1`..`$9` narrows to `String` (every group optional, no group at all, `when /a/, /b/`),
      # - any index is above K, negative, or not a constant Integer, or a Range bound is nil (endless /
      #   beginless),
      # - the slice is empty.
      #
      # K is read from `$1`..`$9` only: the fold declines an index above nine rather than widen its reach.
      # `Scope#forget_match_globals` clears `$10` and above too (#1384), so a binding there is never stale.
      #
      # Issue #4102 — where this fold declines, the dispatcher asks {.in_range_slice}, which answers a slice of any
      # MatchData whose start is provably in range `Array[String?]` rather than RBS's `Array[String?]?`.
      module MatchDataFolding
        MAX_GROUP_GLOBAL = 9
        private_constant :MAX_GROUP_GLOBAL

        module_function

        # @return folded Tuple, or nil to defer.
        def try_dispatch(context)
          receiver = context.receiver
          return nil unless receiver.is_a?(Type::Nominal) && receiver.class_name == "MatchData"

          scope = context.scope
          return nil if scope.nil?

          key = group_key(context)
          return group_read(context.call_node, key, scope) unless key.nil?
          return nil unless last_match_read?(context.call_node, scope)
          return nil unless RegexpFolding.proven_match?(scope.global(:$~))

          highest = highest_bound_group(scope)
          return nil if highest.nil?

          indices = slot_indices(context.method_name, context.args, highest)
          return nil if indices.nil?

          Type::Combinator.tuple_of(*indices.map { |index| slot_type(index, scope) })
        end

        # Issue #4102 — `Array[String?]` for a Range or `(start, length)` slice of a MatchData whose start is in range,
        # or nil to keep the RBS answer. rbs 4.3 (ruby/rbs#3367) types those overloads `Array[String?]?`: like
        # `Array#[]`, the slice is nil when its start lies past the last slot (`m[5..6]` on a one-group match) or its
        # length is negative. Every match has slot 0, and the frame's proven match has one slot per group up to the
        # highest bound `$K`, so a start within that many slots of either end is never nil; without this cut,
        # `$~[1..3].size` on a correct program reported a possible nil receiver. A start the call does not spell as
        # an Integer keeps the RBS answer.
        def in_range_slice(context)
          return nil unless context.method_name == :[]

          start = slice_start(context)
          return nil if start.nil?

          scope = context.scope
          proven = scope && last_match_read?(context.call_node, scope) &&
                   RegexpFolding.proven_match?(scope.global(:$~)) && highest_bound_group(scope)
          slots = 1 + (proven || 0)
          return nil unless start.between?(-slots, slots)

          Type::Combinator.nominal_of(
            "Array",
            type_args: [Type::Combinator.union(Type::Combinator.nominal_of("String"), Type::Combinator.constant_of(nil))]
          )
        end

        # The start of a `[range]` or `[start, length]` slice as an Integer, or nil when the call does not settle
        # it, or for `[start, length]` does not settle a non-negative length. A beginless range starts at 0.
        def slice_start(context)
          case context.args.size
          when 1 then range_start(context.args.first, context.call_node)
          when 2
            start, length = context.args.map { |arg| constant_value(arg) }
            start if start.is_a?(Integer) && length.is_a?(Integer) && !length.negative?
          end
        end

        # A constant Range's Integer begin, or the Integer literal an `a..b` with a non-constant end begins with.
        def range_start(arg, call_node)
          range = constant_value(arg)
          return range_begin(range.begin) if range.is_a?(Range)

          node = call_node.is_a?(Prism::CallNode) ? call_node.arguments&.arguments&.first : nil
          return nil unless node.is_a?(Prism::RangeNode)

          range_begin(node.left.is_a?(Prism::IntegerNode) ? node.left.value : node.left)
        end

        def range_begin(first)
          return 0 if first.nil?

          first if first.is_a?(Integer)
        end

        # Issue #3735 — the group a one-argument `[]` reads: a constant Integer index or a constant String or Symbol
        # name, or nil for any other call.
        def group_key(context)
          return nil unless context.method_name == :[] && context.args.size == 1

          key = constant_value(context.args.first)
          key if key.is_a?(Integer) || key.is_a?(String) || key.is_a?(Symbol)
        end

        # Issue #3735 — `match[key]` for one group, where the engine read the pattern of the match: on the frame's
        # proven match (`$~[key]`, `Regexp.last_match[key]`), through the count and group slots the match edge binds
        # ({RegexpFolding.frame_group_view}); on a local bound to `str.match(re)`, through the construction facts the
        # write recorded (`RegexMatch.match_call_facts`). {RegexpFolding.group_read_type} answers from them; anywhere
        # else, and for a group whose status the walk does not know, the call keeps the RBS answer.
        def group_read(call_node, key, scope)
          view = group_view(call_node, scope)
          view && RegexpFolding.group_read_type(*view, key)
        end

        # `[count, status]` for the match `call_node`'s receiver holds, or nil when the engine does not know its
        # pattern's groups.
        def group_view(call_node, scope)
          if last_match_read?(call_node, scope)
            return nil unless RegexpFolding.proven_match?(scope.global(:$~))

            return RegexpFolding.frame_group_view(scope)
          end
          local = local_match_receiver(call_node, scope)
          return nil if local.nil?

          facts = Narrowing::RegexMatch
          [facts.local_group_count(scope, local), ->(key) { facts.local_group_status(scope, local, key) }]
        end

        # The local a `[]` call reads, when its binding records the groups of the pattern it matched.
        def local_match_receiver(call_node, scope)
          receiver = call_node.is_a?(Prism::CallNode) ? call_node.receiver : nil
          return nil unless receiver.is_a?(Prism::LocalVariableReadNode)
          return nil unless scope.construction_fact?(receiver.name, Narrowing::RegexMatch::MATCH_GROUPS_KNOWN)

          receiver.name
        end

        # The receiver expression reads the frame's current match: `$~`, or `last_match` with no arguments and no block
        # on an expression that types as the core `Regexp` class. A project class that happens to be named `Regexp`
        # (`Foo::Regexp` read as `Regexp` inside `module Foo`) types as its own singleton and does not count.
        def last_match_read?(call_node, scope)
          return false unless call_node.is_a?(Prism::CallNode)

          receiver = call_node.receiver
          case receiver
          when Prism::GlobalVariableReadNode
            receiver.name == :$~
          when Prism::CallNode
            receiver.name == :last_match && receiver.arguments.nil? && receiver.block.nil? &&
              regexp_class?(receiver.receiver, scope)
          else
            false
          end
        end

        def regexp_class?(node, scope)
          return false if node.nil?

          type = scope.type_of(node)
          type.is_a?(Type::Singleton) && type.class_name == "Regexp"
        end

        # The highest N in 1..9 whose `$N` is narrowed to `String`, or nil when none is.
        def highest_bound_group(scope)
          MAX_GROUP_GLOBAL.downto(1).find { |index| string_global?(scope.global(:"$#{index}")) }
        end

        def string_global?(type)
          type.is_a?(Type::Nominal) && type.class_name == "String"
        end

        # The group indices the call reads, in result order, or nil when the call shape is not folded or any index
        # falls outside `0..highest`.
        def slot_indices(method_name, args, highest)
          indices =
            case method_name
            when :[] then index_slice(args)
            when :values_at then values_at_indices(args)
            end
          return nil if indices.nil? || indices.none?
          return nil unless indices.all? { |index| index.between?(0, highest) }

          indices.to_a
        end

        # `[range]` or `[start, length]`. A single index is {.group_read}'s.
        def index_slice(args)
          case args.size
          when 1 then range_indices(args.first)
          when 2 then start_length_indices(*args)
          end
        end

        def range_indices(arg)
          range = constant_value(arg)
          return nil unless range.is_a?(Range)

          first = range.begin
          last = range.end
          return nil unless first.is_a?(Integer) && last.is_a?(Integer)
          return nil if first.negative? || last.negative?

          range
        end

        def start_length_indices(start_arg, length_arg)
          start = constant_value(start_arg)
          length = constant_value(length_arg)
          return nil unless start.is_a?(Integer) && length.is_a?(Integer)
          return nil if start.negative? || length.negative?

          start...(start + length)
        end

        def values_at_indices(args)
          indices = args.map { |arg| constant_value(arg) }
          indices.all?(Integer) ? indices : nil
        end

        def constant_value(type)
          type.is_a?(Type::Constant) ? type.value : nil
        end

        def slot_type(index, scope)
          return Type::Combinator.nominal_of("String") if index.zero?

          RegexpFolding.fold_last_match_group(Type::Combinator.constant_of(index), scope)
        end
      end
    end
  end
end
