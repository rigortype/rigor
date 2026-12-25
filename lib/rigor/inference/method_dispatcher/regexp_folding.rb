# frozen_string_literal: true

require_relative "../../type"
require_relative "singleton_folding"

module Rigor
  module Inference
    module MethodDispatcher
      # Folds `Regexp` class-method calls on statically known arguments.
      #
      # === Supported methods
      #
      # * `escape(str)` / `quote(str)` — escapes regexp meta-characters. Returns `Constant[String]`.
      # * `new(str)` / `new(str, opts)` — constructs a Regexp at fold time when the pattern argument is a
      #   `Constant[String]`. The optional second argument may be a `Constant[Integer]` (flag bits), a
      #   `Constant[true/false]` (IGNORECASE shorthand), or absent. Returns `Constant[Regexp]`.
      # * `compile(str)` / `compile(str, opts)` — `Regexp.compile` is a documented alias of `Regexp.new`;
      #   shares `fold_new` verbatim.
      # * `union(*patterns)` / `union(array)` — builds the combined pattern at inference time when every
      #   element is a `Constant[String]` or `Constant[Regexp]`. Delegates to the real `Regexp.union` so the
      #   zero-arg (`/(?!)/`), single-array-argument, and pre-built-Regexp-argument forms all match Ruby's
      #   own semantics without separate case analysis. Returns `Constant[Regexp]`.
      # * `linear_time?(pattern)` — one `Constant[String]` or `Constant[Regexp]` argument. Returns
      #   `Constant[bool]`.
      #
      # === Non-constant / unsupported cases
      #
      # Returns `nil` (deferring to the next dispatcher tier) when:
      # - the receiver is not `Singleton[Regexp]`,
      # - the required pattern argument is not a `Constant[String]` (or, for `union`/`linear_time?`, not a
      #   `Constant[String]`/`Constant[Regexp]`),
      # - `union` is given more elements than `UNION_LIMIT` or any element fails the constant check,
      # - `linear_time?` is given anything other than exactly one constant argument (a `timeout:` keyword
      #   argument is rejected this way — it would land as a second positional slot),
      # - the method is not in the supported set.
      module RegexpFolding
        REGEXP_ESCAPE_METHODS = Set[:escape, :quote].freeze
        private_constant :REGEXP_ESCAPE_METHODS

        # `.new` and `.compile` are the same C function under two names — both fold identically.
        REGEXP_NEW_METHODS = Set[:new, :compile].freeze
        private_constant :REGEXP_NEW_METHODS

        # `Regexp.union` element cap — same rationale as `SHELLWORDS_SPLIT_LIMIT` / `STRING_ARRAY_LIFT_LIMIT`:
        # keep the fold's work bounded even though the source is a static literal.
        UNION_LIMIT = 64
        private_constant :UNION_LIMIT

        module_function

        # @return folded result, or nil to defer.
        def try_dispatch(context)
          receiver = context.receiver
          method_name = context.method_name
          args = context.args
          return nil unless SingletonFolding.receiver?(receiver, "Regexp")
          return fold_escape(args) if REGEXP_ESCAPE_METHODS.include?(method_name)
          return fold_new(args) if REGEXP_NEW_METHODS.include?(method_name)
          return fold_last_match(context) if method_name == :last_match
          return fold_union(args) if method_name == :union
          return fold_linear_time(args) if method_name == :linear_time?

          nil
        end

        # `Regexp.last_match` reads the same match-data slot the perlish `$~` global tracks. On a
        # proven-match edge — the truthy branch of `if str =~ /re/`, the surviving path of `unless /re/ =~
        # s; raise; end`, a `case`/`when` regex arm — the flow engine has already narrowed `$~` to a
        # non-nil `MatchData` (see `RegexMatch.regex_match_predicate_scopes`). Upstream RBS types
        # `Regexp.last_match` as `() -> MatchData?` / `(int) -> String?`, so without this consult the call
        # drops back to the nilable return even where the surrounding flow has *proven* the match
        # succeeded — re-introducing the `possible nil receiver` the `$~` narrowing exists to remove the
        # moment the code reaches for the match through the method rather than the global.
        #
        # Mirrors the global's narrowing exactly, so it rides the same `Scope#forget_match_globals`
        # invalidation (an intervening call that can re-run a match clears `$~`, and this consult clears
        # with it):
        #
        # * 0-arg  -> `MatchData` (the narrowed `$~`)
        # * `(N)`  -> `String` when capture group N is unconditional on every successful match (the same
        #             set the `$N` globals narrow), `nil` when no match ever sets it (inside a negative
        #             lookaround, #1476), else `String?` (an optional / alternation-reachable
        #             group is nil at runtime even on a successful match).
        # * `(:name)` / `("name")` -> the group's status where the match's pattern was read (issue #3735).
        # * `(0)` and other forms defer to RBS.
        #
        # Issue #2472 — where `$~` is `Dynamic`, or a union with a `Dynamic` member, every form answers that member, as
        # a read of `$~` does: a match the analysis does not read may have rebound it. A test of `$~` itself may narrow
        # it back to `MatchData` while the groups stay unread, so `(N)` answers the `Dynamic` `$N`
        # holds, and a name the one the group count holds.
        #
        # Declines (returns nil -> RBS) whenever `$~` is NOT proven non-nil: no match edge established it,
        # or a falsey edge bound it to `Constant[nil]`. Narrowing only on the proven edge keeps the bare
        # `m = Regexp.last_match; m[...]` (no preceding match) firing exactly as today — this never invents
        # a match.
        def fold_last_match(context)
          scope = context.scope
          return nil if scope.nil?

          match_data = scope.global(:$~)
          args = context.args
          return nil if args.size > 1

          unread = dynamic_member(match_data)
          return unread if unread
          return nil unless proven_match?(match_data)
          return Type::Combinator.nominal_of("MatchData") if args.empty?

          unread = unread_group(args.first, scope)
          return unread if unread

          fold_last_match_group(args.first, scope)
        end

        # The `Dynamic` member of the slot `Regexp.last_match(arg)` reads, or nil: `$&` for 0, `$N` for another
        # Integer, and for a name the group count a read pattern bound.
        def unread_group(arg, scope)
          return nil unless arg.is_a?(Type::Constant)

          key = arg.value
          slot = if name_key?(key) then Narrowing::RegexMatch::PATTERN_READ_GLOBAL
                 elsif key.is_a?(Integer) then key.zero? ? :$& : :"$#{key}"
                 end
          slot && dynamic_member(scope.global(slot))
        end

        def dynamic_member(type)
          members = type.is_a?(Type::Union) ? type.members : [type]
          members.find { |member| member.is_a?(Type::Dynamic) }
        end

        # Narrowed `$~` is a non-nil `Nominal[MatchData]`. A bare `MatchData?` / `nil` / Dynamic binding is
        # NOT a proven match.
        def proven_match?(match_data)
          match_data.is_a?(Type::Nominal) && match_data.class_name == "MatchData"
        end

        # `Regexp.last_match(N)` for a value-pinned positive Integer N. Track the matching `$N` global the
        # predicate edge already narrowed: present (`String`) means the group is unconditional, `nil` (issue
        # #1476: inside a negative lookaround) means no match ever sets it and surfaces `nil`, absent
        # means it is optional / alternation-reachable (nil at runtime on a success), so we surface
        # `String?`. A non-constant or non-positive index defers to RBS.
        #
        # Issue #3735 — a group name (`(:name)`, `("name")`) reads through the frame's group slots instead
        # ({.frame_group_view}, {.group_read_type}): `String` for a name every match sets, `nil` for one no match
        # ever sets (#1476), `String?` for one the walk proves a match may leave unset, and the RBS answer for any
        # other name and wherever the match's pattern was not read.
        def fold_last_match_group(arg, scope)
          return nil unless arg.is_a?(Type::Constant)

          key = arg.value
          if name_key?(key)
            view = frame_group_view(scope)
            return view && group_read_type(*view, key)
          end
          return nil unless key.is_a?(Integer) && key.positive?

          group_global = scope.global(:"$#{key}")
          return nil_type if group_global.is_a?(Type::Constant) && group_global.value.nil?
          return string_type if group_global.is_a?(Type::Nominal) && group_global.class_name == "String"

          maybe_string_type
        end

        def name_key?(key) = key.is_a?(String) || key.is_a?(Symbol)

        # Issue #3735 — `[count, status]` for the frame's proven match when the match edge read its pattern: the
        # group count (`RegexMatch::PATTERN_READ_GLOBAL`) and a reader of each group's status from its slot
        # (`RegexMatch.group_slot`); nil when the pattern was not read, or two ways in read different counts.
        def frame_group_view(scope)
          count = scope.global(Narrowing::RegexMatch::PATTERN_READ_GLOBAL)
          return nil unless count.is_a?(Type::Constant) && count.value.is_a?(Integer)

          [count.value, ->(key) { slot_status(scope.global(Narrowing::RegexMatch.group_slot(key))) }]
        end

        def slot_status(type)
          if type == string_type then :required
          elsif type == maybe_string_type then :optional
          elsif type.is_a?(Type::Constant) && type.value.nil? then :never
          end
        end

        # Issue #3735 — the type of `match[key]` on a match of `count` groups (nil when unknown) whose group statuses
        # `status` reads (`:required`, `:never` (#1476), `:optional` or nil), or nil to keep the RBS answer. Index 0
        # is the whole match. An index past the last group, and a negative one past the first, reads nil in Ruby
        # (`String?`); any other negative index counts back from the last group, so it needs the count. A group or
        # name whose status is unknown keeps the RBS answer.
        def group_read_type(count, status, key)
          if key.is_a?(Integer)
            key += count + 1 if key.negative? && count
            return string_type if key.zero?
            return nil if key.negative? && count.nil?
            return maybe_string_type if key.negative? || (count && key > count)
          end
          group_status_type(status.call(key))
        end

        # The type of a group the walk statuses `:required` (set on every match), `:never` (set on no match,
        # #1476), `:optional` (unset on some match), or nil (unknown: keep the RBS answer).
        def group_status_type(status)
          case status
          when :required then string_type
          when :never then nil_type
          when :optional then maybe_string_type
          end
        end

        def string_type = Type::Combinator.nominal_of("String")

        def nil_type = Type::Combinator.constant_of(nil)

        def maybe_string_type = Type::Combinator.union(string_type, nil_type)

        # `Regexp.escape(str)` / `.quote(str)` — one String arg.
        def fold_escape(args)
          return nil unless args.size == 1

          str = SingletonFolding.constant_string(args.first)
          return nil if str.nil?

          Type::Combinator.constant_of(Regexp.escape(str))
        end

        # `Regexp.new(pattern)` / `Regexp.new(pattern, opts)` — constructs the pattern at inference time.
        # Also serves `Regexp.compile`, its documented alias (`REGEXP_NEW_METHODS`). Delegates to Ruby's
        # real `Regexp.new` so all option forms (Integer flags, `true`/`false`, option strings) are handled
        # without case-analysis; non-constant or invalid arguments decline through to the RBS tier.
        def fold_new(args)
          return nil if args.empty? || args.size > 2

          pattern_arg = args.first
          return nil unless pattern_arg.is_a?(Type::Constant) &&
                            pattern_arg.value.is_a?(String)

          opts = args.size == 2 ? constant_value_or_nil(args[1]) : 0
          return nil if args.size == 2 && opts.nil?

          Type::Combinator.constant_of(Regexp.new(pattern_arg.value, opts))
        rescue StandardError
          nil
        end

        def constant_value_or_nil(type)
          type.is_a?(Type::Constant) ? type.value : nil
        end

        # `Regexp.union(*patterns)` / `Regexp.union(array)` — folds when every pattern element is a
        # `Constant[String]` or `Constant[Regexp]`. A single `Tuple` argument is unpacked exactly like
        # Ruby's own single-array-argument form (`Regexp.union(["a", "b"])`); anything else is treated as
        # the splatted-arguments form, including zero arguments (`Regexp.union()` → `/(?!)/`). Delegates to
        # the real `Regexp.union` so encoding handling, escaping of String elements, and pass-through of
        # already-`Regexp` elements all match Ruby exactly; declines (rescues to `nil`) on an encoding
        # conflict between elements rather than propagating the exception.
        def fold_union(args)
          pattern_args = args.size == 1 && args.first.is_a?(Type::Tuple) ? args.first.elements : args
          return nil if pattern_args.size > UNION_LIMIT
          return nil unless pattern_args.all? { |arg| union_element?(arg) }

          Type::Combinator.constant_of(Regexp.union(*pattern_args.map(&:value)))
        rescue StandardError
          nil
        end

        def union_element?(arg)
          arg.is_a?(Type::Constant) && (arg.value.is_a?(String) || arg.value.is_a?(Regexp))
        end

        # `Regexp.linear_time?(pattern)` — one `Constant[String]` or `Constant[Regexp]` argument. A second
        # argument (the `timeout:` keyword, which lands as an extra positional slot) declines rather than
        # being silently ignored. An invalid String pattern raises `RegexpError` when Ruby compiles it
        # internally; rescued to `nil` like every other fold in this file.
        def fold_linear_time(args)
          return nil unless args.size == 1

          arg = args.first
          return nil unless union_element?(arg)

          Type::Combinator.constant_of(Regexp.linear_time?(arg.value))
        rescue StandardError
          nil
        end
      end
    end
  end
end
