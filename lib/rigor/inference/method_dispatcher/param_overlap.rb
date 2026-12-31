# frozen_string_literal: true

require "rbs"
require_relative "../../type"
require_relative "../../analysis/check_rules/class_object_flow"
require_relative "../../environment/member_consistency"
require_relative "../rbs_type_translator"
require_relative "param_overlap/bounds"
require_relative "param_overlap/free_arguments"
require_relative "rbs_dispatch/receiver_projection"

module Rigor
  module Inference
    module MethodDispatcher
      # ADR-140 WD1 (#3790, slice S1) — the pair oracle: how much of an argument type an RBS parameter type takes.
      # {.verdict} answers `:all` (proven to take every value), `:none` (proven to take none), `:part` (the classes
      # are proven to overlap, with neither `:all` nor `:none` proven; it may be returned where every value is in
      # fact taken, never where none is) or `:unknown`, which is the default of every case. `:all` and `:none` are
      # proofs.
      #
      # The rows are ADR-140's table as amended on 2026-12-07; the amendment lists each narrowing toward
      # `:unknown` and the guard that carries it.
      #
      # {OverloadReach} calls it. A pure function of the RBS environment and the {Context}: no instance state, no memo.
      module ParamOverlap # rubocop:disable Metrics/ModuleLength
        # WD2's order, weakest first: the walk (S2) folds an arm's pairs with it.
        VERDICTS = %i[none unknown part all].freeze

        # Every `RBS::Types` node class that can be a parameter's type, with its row.
        # `spec/rigor/inference/method_dispatcher/param_overlap/totality_spec.rb` fails on a node class in neither
        # this table nor {NOT_PARAMETER_NODES}.
        PARAMETER_ROWS = {
          "Bases::Any" => "untyped: always :all",
          "Bases::Top" => "top: always :all",
          "Bases::Void" => "void: always :all",
          "Bases::Bottom" => "bot: :none for every argument the leaf rows read",
          "Bases::Bool" => "bool: the literal row's join of true and false",
          "Bases::Nil" => "nil: the literal row",
          "Bases::Self" => "self: the class row after the receiver substitution",
          "Bases::Instance" => "instance: the class row after the receiver substitution",
          "Bases::Class" => "unknown: `class` names the receiver's class object, which no call site has measured",
          "Alias" => "the expansion's verdict; unresolved or nested past 8 levels: :unknown",
          "ClassInstance" => "the class row; type arguments only withhold :all, never prove :none",
          "ClassSingleton" => "the class row between class objects; a method type variable reads its bound",
          "Interface" => "method presence on a core or stdlib class, guarded against every way Ruby answers it",
          "Intersection" => "every member :all, or some member :none",
          "Literal" => "an equal Constant :all, a different Constant :none, the same class :part",
          "Optional" => "the union row over the type and nil",
          "Proc" => "unknown: a proc's parameters and return are not compared",
          "Record" => "the class row against Hash, then Acceptance with nothing gradual inside",
          "Tuple" => "the class row against Array, then Acceptance with nothing gradual inside",
          "Union" => "some member :all, every member :none, else :unknown if any is, else :part",
          "Variable" => "a method variable reads its upper bound; a class variable its substitution"
        }.freeze

        # The `RBS::Types` node classes that are never a parameter's type, with why.
        NOT_PARAMETER_NODES = {
          "Function" => "a method type's parameter list, which holds the parameter types",
          "UntypedFunction" => "the `(?)` parameter list, which holds no parameter type",
          "Block" => "a method's block, matched by block presence rather than by a parameter",
          "Bases::Base" => "the abstract superclass of the base types; a parser never builds one"
        }.freeze

        # Every carrier `lib/rigor/type.rb` requires, by how the argument side reads it: `:split` per member,
        # `:class` through `RbsDispatch::ReceiverProjection.receiver_descriptor`, or `:no_evidence`, which answers
        # `:unknown` against every row but the first.
        ARGUMENT_ROWS = {
          "Union" => [:split, "read per member, then combined"],
          "Constant" => [:class, "the value's class, exactly"],
          "Nominal" => [:class, "its class"],
          "Singleton" => [:class, "a class object"],
          "Tuple" => [:class, "an Array"],
          "HashShape" => [:class, "a Hash"],
          "DataClass" => [:class, "the Data class object"],
          "DataInstance" => [:class, "an instance of the Data class"],
          "StructClass" => [:class, "the Struct class object"],
          "StructInstance" => [:class, "an instance of the Struct class"],
          "BoundMethod" => [:class, "a Method"],
          "Refined" => [:class, "its base"],
          "Difference" => [:class, "its base"],
          "FloatRange" => [:class, "a Float"],
          "IntegerRange" => [:class, "an Integer"],
          "Dynamic" => [:no_evidence, "gradual; the walk (S2) passes a union facet's members as lists"],
          "Bot" => [:no_evidence, "no value, so no evidence about one (ADR-140 P3)"],
          "Top" => [:no_evidence, "names no class"],
          "Intersection" => [:no_evidence, "never projected to one class"],
          "Interface" => [:no_evidence, "only ever a Dynamic's facet (ADR-130 WD1)"],
          "App" => [:no_evidence, "a higher-kinded application, never projected to one class"],
          "Result" => [:no_evidence, "a result carrier, never projected to one class"],
          "Maybe" => [:no_evidence, "a maybe carrier, never projected to one class"]
        }.transform_values(&:freeze).freeze

        # The most declared descendants the interface row reads before it declines (`Integer` 0, `IO` 10,
        # `Exception` 335 with the default libraries).
        DESCENDANT_LIMIT = 16
        ALIAS_DEPTH_LIMIT = 8
        NO_TYPE_PARAMS = [].freeze
        EMPTY_TYPE_VARS = {}.freeze

        # What a call site knows beside the two types: the loader, the receiver substitution, and (from S2) a reader of
        # source-defined members. Every argument is positional and may be nil but the loader;
        # `type_vars` maps a class variable's Symbol to a Rigor type.
        #
        # The reader's contract: `source_definers.call(name, member)` answers true when the project's source could make
        # instances of the class or module `name`, or of any class the source declares below it, respond to `member` by
        # any means: a `def`, a mixin, `alias`, an `attr_*`, `define_method`, delegation, or anything else it adds.
        # When in doubt it answers true. `Object`, `Kernel` and `BasicObject` stand for themselves alone: no argument
        # {.proven_missing?} asks about is an instance of one of them and nothing narrower. The interface row asks it
        # for every RBS ancestor of the argument's class, modules included. Since {RbsLoader#descendants_within} reads
        # the RBS alone, a `:none` proof for an argument that is not a `Constant` needs the reader: with no reader it
        # answers `:unknown`.
        class Context
          attr_reader :loader, :self_type, :instance_type, :type_vars, :source_definers

          def initialize(loader, self_type, instance_type, type_vars, source_definers)
            @loader = loader
            @self_type = self_type
            @instance_type = instance_type
            @type_vars = type_vars || EMPTY_TYPE_VARS
            @source_definers = source_definers
            freeze
          end

          def reopened?(class_name, member) = !source_definers.nil? && source_definers.call(class_name, member)

          # {ParamOverlap.apart?} over this context's loader.
          def apart?(lhs, rhs) = ParamOverlap.apart?(lhs, rhs, loader)
        end

        # Classes the core signatures declare that `ruby --disable-gems` does not define: RubyGems', RBS's stand-ins
        # for unnamed classes, and one Ruby no longer has. A spec compares the rest with a Ruby started that way.
        NOT_AT_BOOT = /\A(?:Gem|RBS::Unnamed)::|\ARactor::Selector\z/

        module_function

        # Whether `name` is a class the core signatures declare and Ruby defines before it loads any file.
        def boot_class?(name, loader)
          name = name.to_s.delete_prefix("::")
          loader.declared_in_core?(name) && !loader.rbs_module?(name) && !NOT_AT_BOOT.match?(name)
        end

        # Whether no class is below both `lhs` and `rhs`: two classes Ruby has before it loads a file
        # ({.boot_class?}), which it refuses to give another superclass, by the proof `call.argument-type-mismatch`
        # reads ({Analysis::CheckRules::ClassObjectFlow.provably_disjoint?}). Any other name, a standard library one
        # included, may be bound by the project in a spelling no lookup catches. The class row withholds a binding on
        # it; {Analysis::CheckRules::ClassObjectUnion} reports on it, and proves besides that the names are these
        # classes.
        def apart?(lhs, rhs, loader)
          return false unless boot_class?(lhs, loader) && boot_class?(rhs, loader)

          by_left = (loader.proven_apart_memo[lhs] ||= {})
          by_left.fetch(rhs) do
            proof = Environment::MemberConsistency::RbsProof.new(loader)
            by_left[rhs] = Analysis::CheckRules::ClassObjectFlow.provably_disjoint?(lhs, rhs, loader, proof)
          end
        end

        # @param rbs_type — an `RBS::Types` node, before translation
        # @param arg — the argument's Rigor type
        # @param context — the call site's {Context}
        # @param type_params — the arm's `method_type.type_params` (Array of `RBS::AST::TypeParam`)
        # @param overload — the `RBS::MethodType` the parameter belongs to; without it no interface with type arguments
        #   is proven `:all`
        # @return `:all`, `:part`, `:unknown` or `:none`
        def verdict(rbs_type, arg, context, type_params = NO_TYPE_PARAMS, overload = nil)
          verdict_at(rbs_type, arg, context, type_params, overload, 0)
        end

        # A parameter that is already a Rigor type (a `rigor:v1:param:` override, a substituted bound): `:all` when
        # Acceptance answers yes with nothing gradual in the argument, else `:unknown`.
        # A parameter with anything gradual inside proves nothing.
        def carrier_verdict(param_type, arg)
          return :unknown if gradual_inside?(param_type)

          accepted_whole(param_type, arg)
        end

        # Acceptance's `yes` with nothing gradual in the argument. The parameter is a translated RBS type the caller
        # has already checked with {unprovable_inside?}, so an `untyped` inside it is a real `untyped`.
        def accepted_whole(param_type, arg)
          param_type.accepts(arg, mode: :gradual).yes? && !gradual_inside?(arg) ? :all : :unknown
        end

        def verdict_at(rbs_type, arg, context, type_params, overload, depth)
          if arg.is_a?(Type::Union)
            return combine_argument(arg.members.map do |member|
              verdict_at(rbs_type, member, context, type_params, overload, depth)
            end)
          end

          case rbs_type
          when ::RBS::Types::Bases::Any, ::RBS::Types::Bases::Top, ::RBS::Types::Bases::Void then :all
          when ::RBS::Types::Alias then alias_row(rbs_type, arg, context, type_params, overload, depth)
          when ::RBS::Types::Optional
            param_join([verdict_at(rbs_type.type, arg, context, type_params, overload, depth),
                        leaf(rbs_type, arg, context, type_params, overload, depth)])
          when ::RBS::Types::Union
            param_join(rbs_type.types.map { |member| verdict_at(member, arg, context, type_params, overload, depth) })
          when ::RBS::Types::Intersection
            intersection_join(rbs_type.types.map do |member|
              verdict_at(member, arg, context, type_params, overload, depth)
            end)
          else leaf(rbs_type, arg, context, type_params, overload, depth)
          end
        end

        def alias_row(rbs_type, arg, context, type_params, overload, depth)
          return :unknown if depth >= ALIAS_DEPTH_LIMIT

          expanded = context.loader.expand_type_alias(rbs_type)
          return :unknown if expanded.nil?

          verdict_at(expanded, arg, context, type_params, overload, depth + 1)
        end

        # The leaf rows. An `Optional` reaches here for its `nil` half.
        def leaf(rbs_type, arg, context, type_params, overload, depth)
          return :unknown unless class_evidence?(arg)

          name, kind, = RbsDispatch::ReceiverProjection.receiver_descriptor(arg)
          return :unknown if name.nil?

          argument = Argument.new(name.delete_prefix("::"), kind == :singleton, arg.is_a?(Type::Constant), arg)
          leaf_row(rbs_type, argument, context, type_params, overload, depth)
        end

        def leaf_row(rbs_type, argument, context, type_params, overload, depth)
          case rbs_type
          when ::RBS::Types::Optional, ::RBS::Types::Bases::Nil then literal_row(nil, argument, context)
          when ::RBS::Types::Bases::Bool
            param_join([literal_row(true, argument, context), literal_row(false, argument, context)])
          when ::RBS::Types::Literal then literal_row(rbs_type.literal, argument, context)
          when ::RBS::Types::ClassInstance then class_instance_row(rbs_type, argument, context, type_params)
          when ::RBS::Types::ClassSingleton then singleton_row(rbs_type, argument, context, type_params)
          when ::RBS::Types::Interface then interface_row(rbs_type, argument, context, overload)
          when ::RBS::Types::Variable then variable_row(rbs_type, argument, context, type_params, overload, depth)
          when ::RBS::Types::Bases::Self then substituted(context.self_type, argument, context)
          when ::RBS::Types::Bases::Instance then substituted(context.instance_type, argument, context)
          when ::RBS::Types::Tuple, ::RBS::Types::Record then shape_row(rbs_type, argument, context, type_params)
          when ::RBS::Types::Bases::Bottom then :none
          else :unknown
          end
        end

        # The argument side of a leaf row: its class's `::`-stripped name, whether it is a class object, whether it
        # is exact (a `Constant`), and the carrier itself.
        Argument = Struct.new(:name, :class_object, :exact, :type)

        def class_evidence?(arg)
          row = ARGUMENT_ROWS[arg.class.name.split("::").last]
          !row.nil? && row.first == :class
        end

        # The class row between two names of the same kind (two instance classes, or two class objects).
        def class_row(param_name, arg_name, exact, context)
          loader = context.loader
          param_name = param_name.to_s.delete_prefix("::")
          return :unknown if loader.synthesized_type_names.include?(param_name) ||
                             loader.synthesized_type_names.include?(arg_name)

          case loader.class_ordering(arg_name, param_name)
          when :equal, :subclass then :all
          when :superclass then exact ? :none : :part
          when :disjoint then context.apart?(param_name, arg_name) ? :none : :unknown
          else :unknown
          end
        end

        # The class row of an instance parameter named `param_name`. A class object reads as an exact instance of
        # `Class` only when the loader knows its name as a class; a module object, or a name the RBS does not
        # declare as a class (a source-only module), answers `:unknown`.
        def instance_class_row(param_name, argument, context)
          unless argument.class_object
            row = class_row(param_name, argument.name, argument.exact, context)
            # A literal-shaped carrier (`Tuple`, `HashShape`) is a plain `Array` or `Hash`, never a subclass's
            # instance: `:part` would claim an overlap it does not have.
            return row == :part && shaped?(argument.type) ? :unknown : row
          end
          return :unknown unless known_class?(argument.name, context.loader)

          class_row(param_name, "Class", true, context)
        end

        # Two class objects. `singleton(C)` takes a class object whose singleton class is C's or below it. Included
        # modules are not in a singleton ancestry, so when either name is not a declared class only equal names
        # are decided.
        def singleton_class_row(param_name, arg_name, context)
          param_name = param_name.to_s.delete_prefix("::")
          loader = context.loader
          unless known_class?(param_name, loader) && known_class?(arg_name, loader)
            return param_name == arg_name ? :all : :unknown
          end

          class_row(param_name, arg_name, false, context)
        end

        def known_class?(name, loader)
          loader.class_known?(name) && !loader.rbs_module?(name) && !loader.synthesized_type_names.include?(name)
        end

        # An instance argument against a `singleton(C)` parameter: a `Constant` is never a class object.
        def instance_against_singleton(argument, context)
          return :none if argument.exact

          class_row("Class", argument.name, false, context) == :none ? :none : :unknown
        end

        def class_instance_row(rbs_type, argument, context, type_params)
          row = instance_class_row(rbs_type.name.to_s, argument, context)
          return row unless row == :all && !rbs_type.args.empty?

          provable = !unprovable_inside?(rbs_type, context, type_params, 0)
          provable && accepted_whole(translate(rbs_type, context, type_params), argument.type) == :all ? :all : :unknown
        end

        def singleton_row(rbs_type, argument, context, type_params)
          param_name = rbs_type.name.to_s
          type_param = method_type_param(rbs_type.name, type_params)
          if type_param
            bound = Bounds.upper(type_param)
            return argument.class_object ? :all : instance_against_singleton(argument, context) if bound.nil?
            return :unknown unless bound.is_a?(::RBS::Types::ClassInstance)

            param_name = bound.name.to_s
          end
          return instance_against_singleton(argument, context) unless argument.class_object

          singleton_class_row(param_name, argument.name, context)
        end

        def literal_row(literal, argument, context)
          if argument.exact
            value = argument.type.value
            return value.instance_of?(literal.class) && value == literal ? :all : :none
          end

          row = instance_class_row(literal.class.name, argument, context)
          return row unless row == :all

          # A refinement (`IntegerRange`, `Refined`, …) may exclude the literal, and its class row cannot say.
          refinement?(argument.type) ? :unknown : :part
        end

        def shaped?(type) = type.is_a?(Type::Tuple) || type.is_a?(Type::HashShape)

        def refinement?(type)
          type.is_a?(Type::IntegerRange) || type.is_a?(Type::FloatRange) || type.is_a?(Type::Refined) ||
            type.is_a?(Type::Difference)
        end

        # Type arguments withhold `:all` unless they are the method's own free variables (`[X] (_Each[X])`), which the
        # call may bind to anything: such an interface is read as the bare one ({FreeArguments}).
        def interface_row(rbs_type, argument, context, overload)
          loader = context.loader
          names = loader.interface_method_names(rbs_type.name.to_s)
          return :unknown if names.nil? || !interface_decidable?(argument, loader)

          definition = loader.instance_definition(argument.name)
          return :unknown if definition.nil?

          missing = names.reject { |member| public_member?(definition, member) }
          unless missing.empty?
            closed = core_surface?(rbs_type, argument, loader)
            return closed && proven_missing?(missing, argument, definition, context) ? :none : :unknown
          end
          return :unknown if names.any? { |member| undefined_member?(definition, member) }

          rbs_type.args.empty? || FreeArguments.all?(rbs_type.args, overload) ? :all : :unknown
        end

        # A member the signatures leave out is taken as absent only between a core interface and a class Ruby has
        # before it loads a file. A library's or project's signature may omit a method it has (`CSV#close`, a core
        # extension's `String#blank?`), so there a missing member proves nothing.
        def core_surface?(interface, argument, loader)
          loader.interface_declared_in_core?(interface.name.to_s) && boot_class?(argument.name, loader)
        end

        def interface_decidable?(argument, loader)
          !argument.class_object &&
            !loader.rbs_module?(argument.name) &&
            loader.core_or_stdlib_class?(argument.name)
        end

        # RBS spells a method Ruby undefines on a class (`Complex#<`, `Complex#divmod`) as one returning `bot`.
        def undefined_member?(definition, member)
          definition.methods[member].method_types.all? do |method_type|
            method_type.type.return_type.is_a?(::RBS::Types::Bases::Bottom)
          end
        end

        # A class object answers its own singleton methods, so an argument whose class is `Class` or one of its
        # ancestors (`Module`, `Object`, `BasicObject`) is never proven to lack a member.
        def proven_missing?(missing, argument, definition, context)
          return false unless closed_surface?(argument, definition, context.loader)

          ancestors = definition.ancestors.ancestors.map { |ancestor| ancestor.name.to_s.delete_prefix("::") }
          return false if missing.any? { |member| ancestors.any? { |name| context.reopened?(name, member) } }
          return true if argument.exact
          return false if context.source_definers.nil?

          descendants = context.loader.descendants_within(argument.name, DESCENDANT_LIMIT)
          return false if descendants.nil?

          missing.any? { |member| descendants.none? { |name| carries?(name, member, context.loader) } }
        end

        # Whether what `definition` leaves out is absent: not a class object's singleton side, not a class that answers
        # through `method_missing`, and not one whose signature is a skeleton (issue #4310).
        def closed_surface?(argument, definition, loader)
          loader.class_ordering("Class", argument.name) == :disjoint && !dynamic_responder?(definition, loader) &&
            !loader.skeleton_family?(argument.name)
        end

        # A descendant whose definition does not build may carry the member.
        def carries?(class_name, member, loader)
          definition = loader.instance_definition(class_name)
          definition.nil? || public_member?(definition, member)
        end

        def public_member?(definition, member)
          found = definition.methods[member]
          !found.nil? && found.public?
        end

        # True when a class other than the root of the definition's ancestry defines `method_missing` or
        # `respond_to_missing?` (a `Delegator`), so a member the RBS omits may still answer.
        def dynamic_responder?(definition, loader)
          root = definition.ancestors.ancestors.last.name
          responder?(definition.methods[:method_missing], root, loader) ||
            responder?(definition.methods[:respond_to_missing?], root, loader)
        end

        def responder?(found, root, loader)
          return false if found.nil?

          definer = found.defined_in
          definer != root && !loader.rbs_module?(definer.to_s)
        end

        def variable_row(rbs_type, argument, context, type_params, overload, depth)
          type_param = method_type_param(rbs_type.name, type_params)
          if type_param
            return :unknown unless Bounds.lower(type_param).nil?

            bound = Bounds.upper(type_param)
            return bound.nil? ? :all : verdict_at(bound, argument.type, context, type_params, overload, depth)
          end

          # An unbound class variable may carry a class-level bound the context does not hold.
          bound = context.type_vars[rbs_type.name]
          return :unknown if bound.nil?
          return :all if Type::Combinator.untyped?(bound)

          substituted(bound, argument, context)
        end

        # A parameter that is a Rigor type after the receiver substitution. One with anything gradual inside proves
        # nothing.
        def substituted(param_type, argument, context)
          return :unknown if param_type.nil? || gradual_inside?(param_type)

          name, kind, type_args = RbsDispatch::ReceiverProjection.receiver_descriptor(param_type)
          return carrier_verdict(param_type, argument.type) if name.nil?

          row = substituted_class_row(name.delete_prefix("::"), kind == :singleton, argument, context)
          return row unless row == :all && !type_args.empty?

          carrier_verdict(param_type, argument.type)
        end

        def substituted_class_row(param_name, param_class_object, argument, context)
          return instance_class_row(param_name, argument, context) unless param_class_object
          return instance_against_singleton(argument, context) unless argument.class_object

          singleton_class_row(param_name, argument.name, context)
        end

        def shape_row(rbs_type, argument, context, type_params)
          translated = translate(rbs_type, context, type_params)
          name, = RbsDispatch::ReceiverProjection.receiver_descriptor(translated)
          return :none if name && instance_class_row(name, argument, context) == :none

          provable = !unprovable_inside?(rbs_type, context, type_params, 0)
          provable && accepted_whole(translated, argument.type) == :all ? :all : :unknown
        end

        def method_type_param(type_name, type_params)
          return nil unless type_name.is_a?(Symbol) || type_name.namespace.empty?

          bare = type_name.is_a?(Symbol) ? type_name : type_name.name
          type_params.find { |param| param.name == bare }
        end

        # The overload's own type parameters shadow the receiver's of the same name, at any depth.
        def translate(rbs_type, context, type_params)
          type_vars = context.type_vars
          type_vars = type_vars.except(*type_params.map(&:name)) unless type_vars.empty? || type_params.empty?
          RbsTypeTranslator.translate(
            rbs_type, self_type: context.self_type, instance_type: context.instance_type,
                      type_vars: type_vars, alias_expander: context.loader
          )
        end

        # True when the parameter holds, at any depth, a node Acceptance cannot prove `:all` through: an interface,
        # an intersection, a proc, `self`, `instance`, `class`, a bounded method type variable, or a class variable
        # that is unbound or substituted with anything gradual. An unresolved alias counts.
        def unprovable_inside?(rbs_type, context, type_params, depth)
          return true if depth > ALIAS_DEPTH_LIMIT

          case rbs_type
          when ::RBS::Types::Interface, ::RBS::Types::Intersection, ::RBS::Types::Proc, ::RBS::Types::Bases::Self,
               ::RBS::Types::Bases::Instance, ::RBS::Types::Bases::Class
            true
          when ::RBS::Types::Variable then unprovable_variable?(rbs_type.name, context, type_params)
          when ::RBS::Types::Alias
            expanded = context.loader.expand_type_alias(rbs_type)
            expanded.nil? || unprovable_inside?(expanded, context, type_params, depth + 1)
          else inner_types(rbs_type).any? { |inner| unprovable_inside?(inner, context, type_params, depth) }
          end
        end

        def unprovable_variable?(name, context, type_params)
          type_param = method_type_param(name, type_params)
          return !(Bounds.upper(type_param).nil? && Bounds.lower(type_param).nil?) if type_param

          bound = context.type_vars[name]
          bound.nil? || (!Type::Combinator.untyped?(bound) && gradual_inside?(bound))
        end

        def inner_types(rbs_type)
          case rbs_type
          when ::RBS::Types::ClassInstance then rbs_type.args
          when ::RBS::Types::Optional then [rbs_type.type]
          when ::RBS::Types::Union, ::RBS::Types::Tuple then rbs_type.types
          when ::RBS::Types::Record then rbs_type.all_fields.values.map { |field| field.is_a?(Array) ? field.first : field }
          else NO_TYPE_PARAMS
          end
        end

        # True when the argument holds a `Dynamic` (or is `bot`) at any depth Acceptance looks through.
        def gradual_inside?(arg)
          case arg
          when Type::Dynamic, Type::Bot then true
          when Type::Nominal then arg.type_args.any? { |inner| gradual_inside?(inner) }
          when Type::Tuple then arg.elements.any? { |inner| gradual_inside?(inner) }
          when Type::HashShape then arg.pairs.values.any? { |inner| gradual_inside?(inner) }
          when Type::Union then arg.members.any? { |inner| gradual_inside?(inner) }
          else false
          end
        end

        # A union argument read whole: `:all` or `:none` when every member is, else `:unknown` if any is, else
        # `:part`.
        def combine_argument(verdicts)
          return :all if verdicts.all?(:all)
          return :none if verdicts.all?(:none)

          verdicts.include?(:unknown) ? :unknown : :part
        end

        # A union or optional parameter: `:all` when some member is, `:none` when every member is.
        def param_join(verdicts)
          return :all if verdicts.include?(:all)
          return :none if verdicts.all?(:none)

          verdicts.include?(:unknown) ? :unknown : :part
        end

        def intersection_join(verdicts)
          return :all if verdicts.all?(:all)

          verdicts.include?(:none) ? :none : :unknown
        end

        private_class_method :verdict_at, :alias_row, :leaf, :leaf_row, :class_evidence?, :class_row,
                             :instance_class_row, :singleton_class_row, :known_class?, :refinement?, :shaped?,
                             :accepted_whole,
                             :undefined_member?, :instance_against_singleton, :class_instance_row, :singleton_row,
                             :literal_row, :interface_row, :core_surface?, :interface_decidable?, :proven_missing?,
                             :carries?,
                             :closed_surface?,
                             :public_member?, :dynamic_responder?, :responder?, :variable_row, :substituted,
                             :substituted_class_row, :shape_row, :method_type_param, :translate,
                             :unprovable_inside?, :unprovable_variable?, :inner_types, :gradual_inside?,
                             :combine_argument, :param_join, :intersection_join
      end
    end
  end
end
