# frozen_string_literal: true

require "strscan"

require_relative "../rbs_extended/reporter"
require_relative "../type"
require_relative "../type_node"

module Rigor
  module Builtins
    # Canonical-name registry for the imported-built-in refinement catalogue. See
    # `imported-built-in-types.md` in `docs/type-specification/` for the full catalogue
    # rationale and the kebab-case naming rule.
    #
    # Maps kebab-case names (`non-empty-string`, `positive-int`, `non-empty-array`, …) to the
    # Rigor type each name denotes. The registry is the single integration point for:
    #
    # - The `rigor:v1:return:` RBS::Extended directive
    #   ([`Rigor::RbsExtended.read_return_type_override`](../rbs_extended.rb)), which overrides
    #   a method's RBS-declared return type with a refinement carrier.
    # - The other `RBS::Extended` directives that accept a refinement name in a type position
    #   (`param:`, `assert: x is non-empty-string`, …), which parse through `parse(payload)`.
    # - The display side: `Type::Difference#describe` already recognises the same shapes and
    #   prints the kebab-case spelling without consulting the registry.
    #
    # Names not in the registry resolve to `nil`; callers decide whether to fall back to the
    # RBS-declared type or raise a parse error.
    #
    # The registry covers two surfaces:
    #
    # - **No-argument refinement names** (`non-empty-string`, `non-zero-int`,
    #   `lowercase-string`, …) live in `REGISTRY` and resolve through `lookup(name)`.
    # - **Parameterised refinement payloads** (`non-empty-array[Integer]`,
    #   `non-empty-hash[Symbol, Integer]`, `Integer[5..10]`, and the deprecated `int<5, 10>`)
    #   are accepted by `parse(payload)`. The full grammar is documented on `Parser`. The two
    #   surfaces share `REGISTRY` for the no-arg head names; the parameterised head names live
    #   in `PARAMETERISED_TYPE_BUILDERS` (square-bracket form, type args), `RANGE_HEAD_BUILDERS`
    #   (a numeric class over a range literal) and `PARAMETERISED_INT_BUILDERS` (the deprecated
    #   angle-bracket form, integer bounds).
    module ImportedRefinements
      REGISTRY = {
        "non-empty-string" => -> { Type::Combinator.non_empty_string },
        "non-zero-int" => -> { Type::Combinator.non_zero_int },
        "non-empty-array" => -> { Type::Combinator.non_empty_array },
        "non-empty-hash" => -> { Type::Combinator.non_empty_hash },
        "positive-int" => -> { Type::Combinator.positive_int },
        "non-negative-int" => -> { Type::Combinator.non_negative_int },
        "negative-int" => -> { Type::Combinator.negative_int },
        "non-positive-int" => -> { Type::Combinator.non_positive_int },
        "lowercase-string" => -> { Type::Combinator.lowercase_string },
        "non-lowercase-string" => -> { Type::Combinator.non_lowercase_string },
        "uppercase-string" => -> { Type::Combinator.uppercase_string },
        "non-uppercase-string" => -> { Type::Combinator.non_uppercase_string },
        "numeric-string" => -> { Type::Combinator.numeric_string },
        "non-numeric-string" => -> { Type::Combinator.non_numeric_string },
        "decimal-int-string" => -> { Type::Combinator.decimal_int_string },
        "octal-int-string" => -> { Type::Combinator.octal_int_string },
        "hex-int-string" => -> { Type::Combinator.hex_int_string },
        "non-empty-lowercase-string" => -> { Type::Combinator.non_empty_lowercase_string },
        "non-empty-uppercase-string" => -> { Type::Combinator.non_empty_uppercase_string },
        "literal-string" => -> { Type::Combinator.literal_string },
        "non-empty-literal-string" => -> { Type::Combinator.non_empty_literal_string },
        # ADR-109 WD4 — names for the two Float ranges people mean most; each is an alias of a range.
        "non-nan-float" => -> { Type::Combinator.non_nan_float },
        "finite-float" => -> { Type::Combinator.finite_float }
      }.freeze
      Ractor.make_shareable(REGISTRY)
      private_constant :REGISTRY

      # `name[T]` / `name[K, V]` — type-arg parameterised refinements. Each builder takes an
      # `Array<Rigor::Type>` and returns a `Rigor::Type` (or `nil` on arity / shape mismatch
      # so the caller surfaces a parse failure).
      PARAMETERISED_TYPE_BUILDERS = {
        "non-empty-array" => lambda { |args|
          return nil unless args.size == 1

          Type::Combinator.non_empty_array(args.first)
        },
        "non-empty-hash" => lambda { |args|
          return nil unless args.size == 2

          Type::Combinator.non_empty_hash(args[0], args[1])
        },
        # v0.0.7 — `key_of[T]` and `value_of[T]` type functions. Each takes a single type
        # argument and projects the known-keys (resp. known-values) union out of `T`. See
        # `Type::Combinator.key_of` for the per-shape projection rules. Use `lower_snake` per
        # the imported-built-in-types.md type-function naming rule.
        "key_of" => lambda { |args|
          return nil unless args.size == 1

          Type::Combinator.key_of(args.first)
        },
        "value_of" => lambda { |args|
          return nil unless args.size == 1

          Type::Combinator.value_of(args.first)
        },
        # `int_mask[1, 2, 4]` — every integer representable by a bitwise OR over the listed
        # flags. Each arg must be a `Constant<Integer>`; the parser wraps integer literals for
        # this purpose. Builder declines on any non-integer arg.
        "int_mask" => lambda { |args|
          flags = args.map { |arg| arg.is_a?(Type::Constant) && arg.value.is_a?(Integer) ? arg.value : nil }
          return nil if flags.any?(&:nil?)

          Type::Combinator.int_mask(flags)
        },
        # `int_mask_of[T]` — derives the closure from a finite integer literal type (single
        # Constant<Integer> or a Union of them).
        "int_mask_of" => lambda { |args|
          return nil unless args.size == 1

          Type::Combinator.int_mask_of(args.first)
        },
        # ADR-13 § "Canonical type-function additions" — five shape-projection type functions
        # that the `rigor-typescript-utility-types` plugin (and any other plugin that ships a
        # shape-projection vocabulary) maps onto. Non-shape inputs return the input unchanged;
        # the Resolver records `dynamic.shape.lossy-projection` for them.
        "pick_of" => lambda { |args|
          return nil unless args.size == 2

          Type::Combinator.pick_of(args[0], args[1])
        },
        "omit_of" => lambda { |args|
          return nil unless args.size == 2

          Type::Combinator.omit_of(args[0], args[1])
        },
        "partial_of" => lambda { |args|
          return nil unless args.size == 1

          Type::Combinator.partial_of(args.first)
        },
        "required_of" => lambda { |args|
          return nil unless args.size == 1

          Type::Combinator.required_of(args.first)
        },
        "readonly_of" => lambda { |args|
          return nil unless args.size == 1

          Type::Combinator.readonly_of(args.first)
        }
      }.freeze
      Ractor.make_shareable(PARAMETERISED_TYPE_BUILDERS)
      private_constant :PARAMETERISED_TYPE_BUILDERS

      # `Class[range]` — a numeric class head bounded by a Ruby range literal (ADR-109). The
      # builder receives the `Range` value and returns the carrier, or `nil` when the range is
      # empty or its endpoints are not literals of the head class; `nil` surfaces as the ordinary
      # unresolved-payload diagnostic. `Float` builds a `FloatRange` carrier.
      RANGE_HEAD_BUILDERS = {
        "Integer" => lambda { |range|
          lo = range.begin
          hi = range.end
          return nil unless (lo.nil? || lo.is_a?(Integer)) && (hi.nil? || hi.is_a?(Integer))

          # `1...10` is the set `1..9`: Integer ranges canonicalise to the closed form.
          hi -= 1 if range.exclude_end? && hi.is_a?(Integer)
          return nil if lo.is_a?(Integer) && hi.is_a?(Integer) && lo > hi

          Type::Combinator.integer_range(lo || Type::IntegerRange::NEG_INFINITY, hi || Type::IntegerRange::POS_INFINITY)
        },
        # ADR-109 WD4 — `Float[R]` is the set of Floats `R.cover?` accepts. A missing or `nil` endpoint
        # is the infinity on that side, except that `nil..nil` covers NaN in Ruby and so is `Float`
        # itself; an Integer endpoint coerces (`(0..1).cover?(0.5)` is true); an exclusive end is kept
        # (the carrier canonicalises it for equality), and an empty range declines.
        "Float" => lambda { |range|
          return Type::Combinator.nominal_of("Float") if range.begin.nil? && range.end.nil?

          lo = ImportedRefinements.float_range_endpoint(range.begin, -Float::INFINITY)
          hi = ImportedRefinements.float_range_endpoint(range.end, Float::INFINITY)
          return nil if lo.nil? || hi.nil?

          exclusive = range.exclude_end? && !range.end.nil?
          return nil if lo > (exclusive ? hi.prev_float : hi)

          Type::Combinator.float_range(lo, hi, exclude_end: exclusive)
        }
      }.freeze
      Ractor.make_shareable(RANGE_HEAD_BUILDERS)
      private_constant :RANGE_HEAD_BUILDERS

      # `name<min, max>` — the PHPStan-style integer-bound form ADR-109 deprecates: still parsed so
      # signatures written against v0.1–v0.3 keep resolving, never displayed. Each builder takes an
      # `Array<Integer>` and returns a `Rigor::Type` (or `nil`). Bounds are signed integer
      # literals. A reversed pair (`min` > `max`) is declined as `nil` like every other shape
      # mismatch, so the caller surfaces `dynamic.rbs-extended.unresolved` at the annotation;
      # `Type::IntegerRange` would raise on it instead, which must not escape the analyzer.
      PARAMETERISED_INT_BUILDERS = {
        "int" => lambda { |bounds|
          return nil unless bounds.size == 2
          return nil if bounds[0] > bounds[1]

          Type::Combinator.integer_range(bounds[0], bounds[1])
        }
      }.freeze
      Ractor.make_shareable(PARAMETERISED_INT_BUILDERS)
      private_constant :PARAMETERISED_INT_BUILDERS

      module_function

      # @param name — kebab-case refinement name.
      # @return the matching refinement carrier, or `nil` if the name is
      #   not registered.
      def lookup(name)
        builder = REGISTRY[name.to_s]
        builder&.call
      end

      # @param payload — the trailing payload of a `rigor:v1:return:` (or sibling)
      #   directive. Accepts the bare-name forms `lookup` already handles plus the
      #   parameterised forms documented on {Parser}.
      # @param name_scope —
      #   ADR-13 slice 3 — when provided, the parser consults the scope's `#resolver` chain
      #   after the built-in registry and built-in parametric forms but before the RBS
      #   Nominal fallback. `nil` (default) preserves the slice-1 / slice-2 behaviour of
      #   consulting only built-ins + RBS.
      # @param reporter —
      #   ADR-13 slice 3b — collector that the Resolver feeds `dynamic.shape.lossy-projection`
      #   events into when a shape-projection head (`pick_of`, `omit_of`, `partial_of`,
      #   `required_of`, `readonly_of`) is applied to a carrier that does not preserve shape
      #   information. `nil` (default) suppresses event accumulation; legacy call sites that
      #   have no reporter to thread keep the pre-slice-3b silent fall-through.
      # @param source_location — location attribution for the events the
      #   Resolver records. Carries the annotation's filename / line / column so the runner
      #   can stamp diagnostics with the user-visible source site.
      # @param class_names — issue #3795: an object answering `#resolve(name)` with the absolute class name a
      #   class-shaped name means where the annotated member is declared, or `nil` when it means none
      #   ({Rigor::RbsExtended::PayloadNames}). A `nil` answer makes the payload unresolved. `nil` (default) keeps
      #   class names as written.
      # @return the resolved refinement carrier, or `nil` when the payload
      #   is unparseable or names a refinement / class no registered source resolved.
      def parse(payload, name_scope: nil, reporter: nil, source_location: nil, class_names: nil)
        Parser.new(
          payload.to_s,
          name_scope: name_scope,
          reporter: reporter,
          source_location: source_location,
          class_names: class_names
        ).parse
      end

      # Builder helpers reachable from the Resolver. They live on
      # the module so the Resolver does not have to import the
      # `private_constant` builder hashes.
      def parametric_type_builder(name)
        PARAMETERISED_TYPE_BUILDERS[name]
      end

      def parametric_int_builder(name)
        PARAMETERISED_INT_BUILDERS[name]
      end

      def range_head_builder(name)
        RANGE_HEAD_BUILDERS[name]
      end

      # A Float-head range endpoint as a double: `nil` (absent) is `default`, an Integer literal
      # coerces, a non-NaN Float stands, anything else declines with `nil`.
      def float_range_endpoint(value, default)
        case value
        when nil then default
        when Integer then value.to_f
        when Float then value.nan? ? nil : value
        end
      end

      def known?(name)
        REGISTRY.key?(name.to_s) ||
          PARAMETERISED_TYPE_BUILDERS.key?(name.to_s) ||
          PARAMETERISED_INT_BUILDERS.key?(name.to_s)
      end

      def known_names
        REGISTRY.keys + PARAMETERISED_TYPE_BUILDERS.keys + PARAMETERISED_INT_BUILDERS.keys
      end

      # Recursive-descent parser for the refinement-payload
      # grammar:
      #
      #   type        := simple_name | parametric
      #   simple_name := /[a-z][a-z0-9_-]*/
      #   parametric  := simple_name '[' type_arg_list ']'
      #                | simple_name '<' int_bound_list '>'
      #   type_arg_list := type_arg (',' type_arg)*
      #   type_arg    := range_literal | type | class_name
      #   class_name  := /[A-Z][A-Za-z0-9_]*(?:::[A-Z][A-Za-z0-9_]*)*/
      #   range_literal := endpoint? ('..' | '...') endpoint?     (at least one side written)
      #   endpoint    := signed_int | float_literal | 'nil' | 'Float::INFINITY' | 'Float::MAX'
      #   int_bound_list := signed_int (',' signed_int)*
      #   signed_int  := /-?\d+/
      #
      # Whitespace between tokens is ignored. The parser fails
      # soft (returns `nil` from `parse`) on any deviation so the
      # `RBS::Extended` directive site can fall back to the RBS-declared type rather than
      # crash on a typo.
      #
      # ADR-13 slice 3 split the original "scan + resolve" loop into two passes: the parser
      # emits a {Rigor::TypeNode} AST, and a sibling {Resolver} walks the AST to produce a
      # {Rigor::Type} carrier — consulting the built-in registry, the plugin
      # {Rigor::TypeNode::ResolverChain}, and finally the RBS Nominal fallback in that order.
      # Plugin resolvers never see partial parses.
      class Parser
        def initialize(input, name_scope: nil, reporter: nil, source_location: nil, class_names: nil)
          @scanner = StringScanner.new(input.strip)
          @resolver = Resolver.new(
            name_scope: name_scope,
            reporter: reporter,
            source_location: source_location,
            class_names: class_names
          )
        end

        def parse
          ast = parse_type_ast
          return nil if ast.nil?

          # v0.0.7 — trailing `[K]` indexed-access projects into the parsed type. Multiple
          # `[K]` segments chain (`Tuple[A, B, C][1][0]`). Each segment wraps the previous AST
          # in an {IndexedAccess} node so the chain composes cleanly through the resolver
          # pass.
          ast = parse_indexed_access_chain_ast(ast)
          return nil if ast.nil?
          return nil unless @scanner.eos?

          @resolver.resolve_ast(ast)
        end

        private

        # Refinement names use kebab-case (`non-empty-string`), type-function names use
        # lower_snake (`key_of`, `value_of`, `int_mask`). The regex accepts both shapes; the
        # registry lookup decides which family the name belongs to.
        SIMPLE_NAME = /[a-z][a-z0-9_-]*/
        CLASS_NAME = /[A-Z][A-Za-z0-9_]*(?:::[A-Z][A-Za-z0-9_]*)*/
        SIGNED_INT = /-?\d+/
        # ADR-13 follow-up — literal-key tokens at type-arg position. Symbol literals match
        # Ruby's bare-symbol identifier shape (`:name`); string literals are double-quoted
        # without escape sequences (the most common TS-style key-union shape). The
        # `?<value>` capture lets the parser pull the inner text without post-stripping the
        # delimiter.
        SYMBOL_LITERAL = /:(?<value>[a-zA-Z_][a-zA-Z0-9_]*[?!=]?)/
        STRING_LITERAL = /"(?<value>[^"\\]*)"/
        # ADR-109 — a Ruby range literal at type-arg position, `1..10` / `1...10` / `1..` / `..10` /
        # `nil..nil`, and for the Float head `0.0...1.0` / `1e-3..` / `-Float::INFINITY..Float::MAX`.
        # Tried before the class-name and integer scans so `Float::INFINITY..` and `1..10` are not
        # consumed as a class name or a bare integer; the operator is mandatory, so a bare integer or
        # constant never matches. `..` with nothing on either side is not Ruby and is rejected after
        # the match.
        RANGE_ENDPOINT = /-?(?:\d+(?:\.\d+)?(?:[eE][+-]?\d+)?|Float::INFINITY|Float::MAX)|nil/
        RANGE_LITERAL = /(?<lo>#{RANGE_ENDPOINT})?\s*(?<op>\.\.\.?)\s*(?<hi>#{RANGE_ENDPOINT})?/
        private_constant :SIMPLE_NAME, :CLASS_NAME, :SIGNED_INT, :SYMBOL_LITERAL, :STRING_LITERAL,
                         :RANGE_ENDPOINT, :RANGE_LITERAL

        def parse_type_ast
          if (class_name = @scanner.scan(CLASS_NAME))
            return parse_class_arg_tail_ast(class_name)
          end

          name = @scanner.scan(SIMPLE_NAME)
          return nil if name.nil?

          case @scanner.peek(1)
          when "[" then parse_bracket_args_ast(name)
          when "<" then parse_angle_bounds_ast(name)
          else          TypeNode::Identifier.new(name: name)
          end
        end

        def parse_indexed_access_chain_ast(ast)
          loop do
            skip_ws
            break unless @scanner.peek(1) == "["

            @scanner.getch
            args = parse_type_arg_list_ast
            return nil if args.nil? || args.size != 1
            return nil unless @scanner.getch == "]"

            ast = TypeNode::IndexedAccess.new(receiver: ast, key: args.first)
          end
          ast
        end

        def parse_bracket_args_ast(name)
          @scanner.getch # consume '['
          args = parse_type_arg_list_ast
          return nil if args.nil?
          return nil unless @scanner.getch == "]"

          TypeNode::Generic.new(head: name, args: args)
        end

        def parse_angle_bounds_ast(name)
          @scanner.getch # consume '<'
          bounds = parse_int_bound_list
          return nil if bounds.nil?
          return nil unless @scanner.getch == ">"

          TypeNode::Generic.new(
            head: name,
            args: bounds.map { |b| TypeNode::IntegerLiteral.new(value: b) }
          )
        end

        def parse_type_arg_list_ast
          collect_separated_list { parse_type_arg_ast }
        end

        def parse_int_bound_list
          collect_separated_list { parse_int_bound }
        end

        def collect_separated_list
          items = []
          loop do
            skip_ws
            item = yield
            return nil if item.nil?

            items << item
            skip_ws
            break unless @scanner.peek(1) == ","

            @scanner.getch # consume ','
          end
          items
        end

        # ADR-13 follow-up — admits `:a | "b"` literal-union
        # forms by parsing a single arg first, then optionally
        # folding a chain of `| <single_arg>` into a
        # {TypeNode::Union}. Leaves the existing single-arg
        # path bit-for-bit untouched when no `|` follows.
        def parse_type_arg_ast
          skip_ws
          first = parse_single_type_arg_ast
          return nil if first.nil?

          members = [first]
          loop do
            skip_ws
            break unless @scanner.peek(1) == "|"

            @scanner.getch
            skip_ws
            following = parse_single_type_arg_ast
            return nil if following.nil?

            members << following
          end

          members.size == 1 ? first : TypeNode::Union.new(nodes: members)
        end

        def parse_single_type_arg_ast
          if (range = scan_range_literal)
            range
          elsif (class_name = @scanner.scan(CLASS_NAME))
            parse_class_arg_tail_ast(class_name)
          elsif (literal = @scanner.scan(SIGNED_INT))
            TypeNode::IntegerLiteral.new(value: Integer(literal))
          elsif @scanner.scan(SYMBOL_LITERAL)
            TypeNode::SymbolLiteral.new(value: @scanner[:value].to_sym)
          elsif @scanner.scan(STRING_LITERAL)
            TypeNode::StringLiteral.new(value: @scanner[:value])
          else
            parse_type_ast
          end
        end

        # Class-name-headed type argument with optional `[T_1, …]` type-args tail. Used so
        # `key_of[Hash[Symbol, Integer]]` parses as the projection of a parameterised nominal
        # carrier rather than rejecting the inner brackets.
        def parse_class_arg_tail_ast(class_name)
          return TypeNode::Identifier.new(name: class_name) unless @scanner.peek(1) == "["

          @scanner.getch # consume '['
          args = parse_type_arg_list_ast
          return nil if args.nil?
          return nil unless @scanner.getch == "]"

          TypeNode::Generic.new(head: class_name, args: args)
        end

        def parse_int_bound
          skip_ws
          literal = @scanner.scan(SIGNED_INT)
          return nil if literal.nil?

          Integer(literal)
        end

        # Returns a {TypeNode::RangeLiteral} when the scanner sits on a Ruby range literal, `nil`
        # otherwise (a bare `..` with no endpoint is consumed, then rejected). `nil` and an absent
        # endpoint both become Ruby's `nil` endpoint; the two spellings denote the same range.
        def scan_range_literal
          return nil unless @scanner.scan(RANGE_LITERAL)

          lo = @scanner[:lo]
          hi = @scanner[:hi]
          return nil if lo.nil? && hi.nil?

          TypeNode::RangeLiteral.new(
            value: Range.new(range_endpoint(lo), range_endpoint(hi), @scanner[:op] == "...")
          )
        end

        # The endpoint as the Ruby value the token denotes: an Integer literal stays an Integer (the
        # `Integer` head needs to tell `1` from `1.0`), a Float literal or one of the four spelled
        # constants becomes the double.
        def range_endpoint(token)
          case token
          when nil, "nil" then nil
          when "Float::INFINITY" then Float::INFINITY
          when "-Float::INFINITY" then -Float::INFINITY
          when "Float::MAX" then Float::MAX
          when "-Float::MAX" then -Float::MAX
          when /[.eE]/ then Float(token)
          else Integer(token)
          end
        end

        def skip_ws
          @scanner.skip(/\s+/)
        end
      end
      private_constant :Parser

      # AST → {Rigor::Type} resolver. ADR-13's resolution order for every named-type
      # production:
      #
      #   1. Built-in `ImportedRefinements.lookup` (no-arg
      #      refinements like `non-empty-string`).
      #   2. Built-in parametric builders
      #      (`PARAMETERISED_TYPE_BUILDERS` for `[...]` forms,
      #      `PARAMETERISED_INT_BUILDERS` for `<...>` forms).
      #   3. Plugin resolver chain from the supplied
      #      {Rigor::TypeNode::NameScope}, if any.
      #   4. RBS Nominal fallback for class-shaped names
      #      (PascalCase head, with or without type args).
      #
      # Returns `nil` when every step declined — preserves the parser's fail-soft contract so
      # callers fall back to the RBS-declared type instead of raising.
      class Resolver
        # ADR-13 slice 3b — heads that consume a shape-bearing first argument. When the first
        # arg is not a `HashShape` / `Tuple` (per
        # {Rigor::Type::Combinator.shape_projection_lossy?}), the projection degrades to
        # "input unchanged" and the Resolver records a `dynamic.shape.lossy-projection` event
        # on the reporter (if any).
        SHAPE_PROJECTION_HEADS = %w[pick_of omit_of partial_of required_of readonly_of].freeze
        private_constant :SHAPE_PROJECTION_HEADS

        def initialize(name_scope: nil, reporter: nil, source_location: nil, class_names: nil)
          @class_names = class_names
          @chain = name_scope&.resolver
          @class_context = name_scope&.class_context
          @type_alias_table = name_scope&.type_alias_table || {}
          @reporter = reporter
          @source_location = source_location
        end

        # ADR-13 follow-up — every leaf-literal AST node (`IntegerLiteral` / `SymbolLiteral` /
        # `StringLiteral` / `RangeLiteral`) carries a Ruby value that lifts directly to a `Constant<value>`
        # carrier through the same helper.
        LITERAL_AST_NODES = [
          TypeNode::IntegerLiteral, TypeNode::SymbolLiteral, TypeNode::StringLiteral, TypeNode::RangeLiteral
        ].freeze
        private_constant :LITERAL_AST_NODES

        def resolve_ast(node)
          case node
          when TypeNode::Identifier    then resolve_identifier(node)
          when TypeNode::Generic       then resolve_generic(node)
          when TypeNode::IndexedAccess then resolve_indexed_access(node)
          when TypeNode::Union         then resolve_union(node)
          when *LITERAL_AST_NODES      then Type::Combinator.constant_of(node.value)
          end
        end

        # ADR-13 follow-up — resolves each node recursively and folds into a
        # `Type::Combinator.union(...)`. When any node resolves to `nil` (unknown name,
        # plugin decline, RBS Nominal fallback miss), the whole union collapses to `nil` so
        # the caller falls back to the underlying RBS-declared type rather than a
        # half-resolved Union carrier.
        def resolve_union(node)
          resolved = node.nodes.map { |child| resolve_ast(child) }
          return nil if resolved.any?(&:nil?)

          Type::Combinator.union(*resolved)
        end

        # Public {Rigor::Plugin::TypeNodeResolver}-shaped interface so a
        # {Rigor::TypeNode::NameScope} can point its `#resolver` at the Resolver itself.
        # Plugin resolvers call `scope.resolver.resolve(arg, scope)` to recursively resolve a
        # nested argument through the FULL pass (built-in registry → plugin chain → RBS
        # fallback), not just back through the chain. The `_scope` argument is ignored — the
        # Resolver owns the scope state internally.
        def resolve(node, _scope)
          resolve_ast(node)
        end

        private

        CLASS_SHAPED_HEAD = /\A[A-Z]/
        private_constant :CLASS_SHAPED_HEAD

        def resolve_identifier(node)
          if class_shaped?(node.name)
            chain_type = consult_chain(node)
            return chain_type unless chain_type.nil?

            return class_nominal(node.name)
          end

          builtin = ImportedRefinements.lookup(node.name)
          return builtin unless builtin.nil?

          consult_chain(node)
        end

        def resolve_generic(node)
          # ADR-109 — `Integer[1..10]`. A range literal under a numeric head is that head's range
          # refinement or nothing: an empty or malformed range declines here rather than falling
          # through to a `Nominal[Integer, [Constant<Range>]]` the RBS fallback would otherwise build.
          return resolve_range_head(node) if range_headed?(node)

          builtin = try_builtin_parametric(node)
          return builtin unless builtin.nil?

          chain_type = consult_chain(node)
          return chain_type unless chain_type.nil?

          return nil unless class_shaped?(node.head)

          args = resolve_args(node.args)
          return nil if args.nil?

          class_nominal(node.head, args)
        end

        # The instance type of a class-shaped name, read where the annotated member is declared when the parse has
        # a `class_names` resolver (#3795), or `nil` when the name means no class there.
        def class_nominal(name, type_args = Type::Nominal::EMPTY_TYPE_ARGS)
          resolved = @class_names ? @class_names.resolve(name) : name
          return nil if resolved.nil?

          Type::Combinator.nominal_of(resolved, type_args: type_args)
        end

        def resolve_indexed_access(node)
          receiver = resolve_ast(node.receiver)
          return nil if receiver.nil?

          key = resolve_ast(node.key)
          return nil if key.nil?

          Type::Combinator.indexed_access(receiver, key)
        end

        def try_builtin_parametric(node)
          try_parametric_type_builder(node) || try_parametric_int_builder(node)
        end

        def range_headed?(node)
          !ImportedRefinements.range_head_builder(node.head).nil? &&
            node.args.any?(TypeNode::RangeLiteral)
        end

        # Exactly one range literal under the head; `Integer[1..10, 3]` is not a range refinement.
        # Anything else under the same head (`Integer[Foo]`) keeps its pre-ADR-109 path.
        def resolve_range_head(node)
          return nil unless node.args.size == 1

          ImportedRefinements.range_head_builder(node.head).call(node.args.first.value)
        end

        def try_parametric_type_builder(node)
          builder = ImportedRefinements.parametric_type_builder(node.head)
          return nil if builder.nil?

          args = resolve_args(node.args)
          return nil if args.nil?

          result = builder.call(args)
          record_lossy_projection_if_applicable(node, args, result)
          result
        end

        # ADR-13 slice 3b — record one `dynamic.shape.lossy-projection` event per (head, position) pair when
        # the projection actually degraded. The builders return the source carrier unchanged on
        # non-HashShape / non-Tuple receivers (see `Type::Combinator.pick_of` / `omit_of` and the
        # HashShape-only `partial_of` / `required_of` / `readonly_of`), so detection is "first arg was lossy".
        #
        # Issue #805 — the `RBS::Location` is flattened to `(path, line, column)` here, at record time: the
        # entry is drained out of every fork-pool worker, and a location survives neither the drain's
        # `Marshal.dump` nor its cross-worker dedup (see {Rigor::RbsExtended::Reporter}).
        def record_lossy_projection_if_applicable(node, args, result)
          return if @reporter.nil?
          return if result.nil?
          return unless SHAPE_PROJECTION_HEADS.include?(node.head)
          return if args.empty?
          return unless Type::Combinator.shape_projection_lossy?(args.first)

          path, line, column = RbsExtended::Reporter.position_of(@source_location)
          @reporter.record_lossy_projection(head: node.head, path: path, line: line, column: column)
        end

        def try_parametric_int_builder(node)
          builder = ImportedRefinements.parametric_int_builder(node.head)
          return nil if builder.nil?

          bounds = node.args.map { |a| a.is_a?(TypeNode::IntegerLiteral) ? a.value : nil }
          return nil if bounds.any?(&:nil?)

          result = builder.call(bounds)
          record_deprecated_form(node, bounds, result) unless result.nil?
          result
        end

        # ADR-109 WD3 — the angle-bracket form still resolves, and the run says so once per annotation with
        # the spelling the same type now displays as. Recorded only when the payload resolved: an
        # unresolvable one already surfaces as `dynamic.rbs-extended.unresolved`, and a second row for it
        # would name a replacement for something that never parsed.
        def record_deprecated_form(node, bounds, result)
          return if @reporter.nil?

          path, line, column = RbsExtended::Reporter.position_of(@source_location)
          @reporter.record_deprecated_form(
            payload: "#{node.head}<#{bounds.join(', ')}>", replacement: result.describe,
            path: path, line: line, column: column
          )
        end

        def resolve_args(args)
          resolved = args.map { |a| resolve_ast(a) }
          resolved.any?(&:nil?) ? nil : resolved
        end

        def consult_chain(node)
          return nil if @chain.nil?

          scope = TypeNode::NameScope.new(
            resolver: self,
            class_context: @class_context,
            type_alias_table: @type_alias_table
          )
          @chain.resolve(node, scope)
        end

        def class_shaped?(name)
          name.match?(CLASS_SHAPED_HEAD)
        end
      end
      private_constant :Resolver
    end
  end
end
