# frozen_string_literal: true

require "prism"

require_relative "files"
require_relative "target"
require_relative "syntactic_lane"
require_relative "../../type"
require_relative "../../source/node_walker"
require_relative "../../inference/method_dispatcher"
require_relative "../../reflection/definition_answer"
require_relative "../../reflection/local_binding"
require_relative "../../analysis/check_rules/receiver_predicates"

module Rigor
  module LanguageServer
    class DefinitionProvider
      # #143 S4 (issue #3564) — the lane that types the buffer: a call with a receiver (`x.greet`, `self.greet`,
      # `x&.greet`, `Foo.new`), an implicit-self call in a block, a lambda, a class body or outside a `def`, and an
      # implicit-self call in a `def` discovery files under no owner. The receiver's class and side come from its
      # type, and `self`'s from the scope the typer built at the call; the candidates and their sites come from the
      # fold the typed scope was seeded from, as the syntactic lane reads them ({Reflection::DefinitionAnswer}).
      #
      # It reaches the typed buffer through {ProjectContext#with_scope_index}, once per request, and reads the
      # fold's bundles from the index it yields ({PositionIndex#fold}), so a request folds at most once.
      #
      # A single wrong location is the worst answer, so the lane refuses wherever the type does not name the class
      # Ruby dispatches on:
      #
      # - `opaque_receiver` for a receiver typed `Dynamic`, `top`, `bot`, an intersection or any other carrier with
      #   no class, or a union holding one; and for a local that the scope declaring it extends, opens a singleton
      #   class on, or defines a singleton method on, whose type the typer does not widen.
      # - `unknown_self` for a call whose `self` the typer does not model: in a block it cannot prove runs under
      #   its caller's `self` (issue #316: `instance_exec` is indistinguishable from `each` without the callee), in a
      #   `def` written in such a block, at the top level, in a singleton `def` of an object. A receiver read from
      #   `self` there (`self`, an instance variable, an implicit-self call) is `self`'s too.
      # - `generated` for a member a plugin supplies (a model's column reader, an association): the tables do not
      #   hold it, so a project `def` of the name further up the chain is not what Ruby calls.
      class TypedLane
        Result = SyntacticLane::Result

        Sites = Reflection::DefinitionSites
        Answer = Reflection::DefinitionAnswer
        ReceiverPredicates = Analysis::CheckRules::ReceiverPredicates
        private_constant :Sites, :Answer, :ReceiverPredicates

        # The calls on a local that give it methods its type does not show: a module mixed into its singleton
        # class, a singleton method, a body run with the local as `self`.
        WIDENING_CALLS = %i[extend define_singleton_method singleton_class instance_eval instance_exec].freeze
        # A receiver whose value is read from `self`: an implicit-self call, `self`, an instance variable, `super`.
        SELF_READS = [Prism::SelfNode, Prism::InstanceVariableReadNode, Prism::SuperNode,
                      Prism::ForwardingSuperNode].freeze
        # Where `Foo.new` falls through to `initialize`, and `initialize` to the class's own sites: no project
        # definer answers.
        UNANSWERED = %i[no_definer rbs_site_unavailable].freeze
        # The types whose value is of exactly the class they name, and the receivers that name a class object.
        EXACT_TYPES = [Type::Constant, Type::Tuple, Type::HashShape].freeze
        CONSTANTS = [Prism::ConstantReadNode, Prism::ConstantPathNode].freeze
        private_constant :WIDENING_CALLS, :SELF_READS, :UNANSWERED, :EXACT_TYPES, :CONSTANTS

        # @param files — the request's {Files}.
        def initialize(path:, entry:, files:, project_context:)
          @path = path
          @entry = entry
          @files = files
          @project_context = project_context
        end

        # The answer for the call whose name holds byte `offset` of the buffer, read in the buffer's typed index.
        # @return a {Result}.
        def answer(offset)
          @project_context.with_scope_index(@path, @entry) { |position| answer_in(position, offset) }
        end

        # The same answer read against `position` (a {PositionIndex}: the parse, the seeded scope, the fold it was
        # seeded from and the scope index over the parse).
        def answer_in(position, offset)
          root = position.parse_result.value
          path = Target.path_to(root, offset)
          target = Target.at(root, offset)
          return result(Answer.refusal(:no_target)) unless target.is_a?(Target::Call) || target.is_a?(Target::SelfCall)

          sites = Sites.for_fold(position.fold, source: @files.method(:bytes_of))
          return result(Answer.refusal(:no_target)) unless sites.reads?(@path)

          result(Reading.new(path: @path, position: position, sites: sites, nodes: path, call: target.node).answer)
        end

        private

        def result(answer) = Result.new(**answer.to_h)

        # One answer: the `call` that ends `nodes` (the nodes from the root down to it), read against `position`.
        #
        # A member is one class the receiver may be, as `[class_name, sides, type]`: its name, the sides the call
        # reads it on, and the type it was read from.
        class Reading
          def initialize(path:, position:, sites:, nodes:, call:)
            @path = path
            @root = position.parse_result.value
            @scope = position.scope
            @index = position.index
            @sites = sites
            @nodes = nodes
            @call = call
          end

          def answer
            members = @call.receiver.nil? || @call.receiver.is_a?(Prism::SelfNode) ? self_members : receiver_members
            return members if members.is_a?(Answer::Answer)

            refined = SyntacticLane.refinement_test(@root, @call, @scope)
            Answer.union(members.map { |class_name, sides, type| member_answer(class_name, sides, type, refined) })
          end

          private

          # `self`'s class, on the sides a `def` of it runs on: the ones discovery filed the enclosing `def` under
          # where `self` is that `def`'s owner (both for a `def` `module_function` covers), and the singleton side
          # too for an instance of a module that extends itself.
          def self_members
            return Answer.refusal(:unknown_self) unless self_known?

            type = @index[@call].self_type
            found = type && class_of(type)
            return Answer.refusal(:unknown_self) if found.nil?

            class_name, side = found
            key = enclosing_key
            sides = key && key.owner == class_name && key.sides.include?(side) ? key.sides : [side]
            [[class_name, Answer.self_sides(class_name, sides, scope: @scope), type]]
          end

          # The discovery key of the innermost `def` around the call, or nil.
          def enclosing_key
            definition = @nodes[0...-1].rfind { |node| node.is_a?(Prism::DefNode) }
            definition && @sites.def_key(@path, definition.location.start_offset, definition.location.end_offset)
          end

          def receiver_members
            receiver = @call.receiver
            base = receiver_root(receiver)
            return Answer.refusal(:unknown_self) if self_read?(base) && !self_known?
            return Answer.refusal(:opaque_receiver) if widened_local?(base) || overridden_source?(receiver, base)

            # A receiver that is always `nil` under `&.` leaves no member, and the union of none is `no_definer`.
            members_of(@index[receiver].type_of(receiver)) || Answer.refusal(:opaque_receiver)
          end

          # The classes a receiver of `type` may be, or nil when one member names none. `x&.m` never calls `m` on
          # `nil`.
          def members_of(type)
            types = type.is_a?(Type::Union) ? type.members : [type]
            types = types.reject { |member| nil_type?(member) } if @call.safe_navigation?
            found = types.map do |member|
              class_name, side = class_of(member)
              return nil if class_name.nil?

              [class_name, [side], member]
            end
            found.uniq { |class_name, sides, _type| [class_name, sides] }
          end

          # The class and side a type dispatches on, as `call.undefined-method` reads it; nil for a type that names
          # no class.
          def class_of(type)
            return [type.class_name, :singleton] if type.is_a?(Type::Singleton)

            class_name = ReceiverPredicates.concrete_class_name(type)
            class_name && [class_name, :instance]
          end

          def nil_type?(type)
            return type.value.nil? if type.is_a?(Type::Constant)

            type.is_a?(Type::Nominal) && type.class_name == "NilClass"
          end

          def member_answer(class_name, sides, type, refined)
            return Answer.refusal(:generated) if generated?(type)
            return new_answer(class_name, type, refined) if constructor?(sides)

            own = Answer.for_method(class_name, @call.name, sides, scope: @scope, sites: @sites, refined: refined)
            descendants(own, class_name, @call.name, sides, type)
          end

          # An answer widened by what a project subclass, includer or extender of `class_name` defines ahead of it,
          # where the receiver may be one: `self` (implicit or written), and a receiver whose value is not of exactly
          # its class. A constant is the class object it names, and a literal and `Foo.new` an instance of exactly
          # `Foo`. Where the module's includers are beyond the tables, `self` is `unknown_self` and a receiver
          # `opaque_receiver`.
          def descendants(answer, class_name, name, sides, type)
            receiver = @call.receiver
            return answer if !receiver.nil? && exact?(receiver, type)

            open = receiver.nil? || receiver.is_a?(Prism::SelfNode) ? :unknown_self : :opaque_receiver
            Answer.with_descendants(answer, class_name, name, sides, scope: @scope, sites: @sites, open: open)
          end

          def exact?(receiver, type)
            return true if EXACT_TYPES.any? { |kind| type.is_a?(kind) } || CONSTANTS.include?(receiver.class)

            receiver.is_a?(Prism::CallNode) && receiver.name == :new && CONSTANTS.include?(receiver.receiver.class)
          end

          # Whether a plugin supplies the member of `type`: the typer's own plugin tiers answer the name on it.
          def generated?(type)
            Inference::MethodDispatcher.plugin_member_answers?(call_node: @call, scope: @index[@call],
                                                               receiver_type: type, method_name: @call.name)
          rescue StandardError
            true
          end

          def constructor?(sides) = @call.name == :new && !@call.receiver.nil? && sides == [:singleton]

          # `Foo.new`: a project `self.new` where one answers; else `initialize`; else, where no project definer
          # answers that either, the class's own sites.
          def new_answer(class_name, type, refined)
            own = Answer.for_method(class_name, :new, [:singleton], scope: @scope, sites: @sites, refined: refined)
            own = descendants(own, class_name, :new, [:singleton], type)
            return own unless UNANSWERED.include?(own.reason)

            initializer = Answer.for_method(class_name, :initialize, [:instance], scope: @scope, sites: @sites,
                                                                                  refined: refined)
            initializer = descendants(initializer, class_name, :initialize, [:instance], type)
            return initializer unless UNANSWERED.include?(initializer.reason)

            Answer.for_declaration(class_name, sites: @sites)
          end

          # Whether the typer models the `self` of the call: at the call, and at every `def` around it, which a
          # block may have run on another object (a `def` in an `included do` block lands on the includer).
          def self_known?
            [@call, *@nodes.grep(Prism::DefNode)].all? { |node| modelled_self?(@index[node]) }
          end

          # A scope whose `self` is the caller's own: no block mark, or the mark of a block proved to run under its
          # caller's `self` (`Scope::PRESERVED_BLOCK_SELF`), which is neither the opaque mark nor a walked one.
          def modelled_self?(scope)
            !scope.block_self_unknown? || (!scope.opaque_block_self? && !scope.walked_block_self_unknown?)
          end

          # Whether the receiver's value may come from a method or an instance variable write the static class does
          # not name ({Reflection::DefinitionAnswer::Overrides.overridable?}): a call in its chain, or in a write of
          # the local it starts at, on a receiver that may be a project subclass's or includer's instance, or an
          # instance variable such a class writes. The typer types each from the static class alone.
          def overridden_source?(receiver, base)
            values = [receiver]
            values.concat(local_writes(base)) if base.is_a?(Prism::LocalVariableReadNode)
            values.any? { |value| chain_overridden?(value) }
          end

          def chain_overridden?(node)
            while node.is_a?(Prism::CallNode)
              return true if link_overridden?(node)

              node = node.receiver
            end
            node.is_a?(Prism::InstanceVariableReadNode) && ivar_overridden?(node)
          end

          # Whether the method `call` runs may be an override: on `self`, or on a receiver whose value is not of
          # exactly its class.
          def link_overridden?(call)
            receiver = call.receiver
            if receiver.nil? || receiver.is_a?(Prism::SelfNode)
              type = @index[call].self_type
            else
              type = @index[receiver].type_of(receiver)
              return false if exact?(receiver, type)
            end
            classes_of(type).any? do |class_name, side|
              Answer::Overrides.overridable?(class_name, call.name, side, @scope)
            end
          end

          def ivar_overridden?(node)
            type = @index[node].self_type
            classes_of(type).any? do |class_name, side|
              side == :instance && Answer::Overrides.ivar_written_below?(class_name, node.name, @scope)
            end
          end

          # The classes a type names, none for one that names none (which the receiver's own type refuses).
          def classes_of(type)
            return [] if type.nil?

            (type.is_a?(Type::Union) ? type.members : [type]).filter_map { |member| class_of(member) }
          end

          # The values the local `node` reads was written with in the scope that declares it.
          def local_writes(node)
            binding = Reflection::LocalBinding.at(@root, node.location.start_offset)
            return [] unless binding.is_a?(Reflection::LocalBinding)

            binding.occurrences.filter_map do |occurrence|
              occurrence.node.value if occurrence.role == :write && occurrence.node.respond_to?(:value)
            end
          end

          # The node a receiver's value is read from: past every call with a receiver, to the local, constant,
          # literal, `self` or receiverless call it starts at.
          def receiver_root(node)
            node = node.receiver while node.is_a?(Prism::CallNode) && node.receiver
            node
          end

          def self_read?(node) = SELF_READS.include?(node.class) || (node.is_a?(Prism::CallNode) && node.receiver.nil?)

          # Whether the receiver is a local that the scope declaring it widens: an occurrence of the local is the
          # receiver of one of {WIDENING_CALLS}, the object of `class << x`, or the receiver of `def x.name`.
          def widened_local?(node)
            return false unless node.is_a?(Prism::LocalVariableReadNode)

            binding = Reflection::LocalBinding.at(@root, node.location.start_offset)
            return false unless binding.is_a?(Reflection::LocalBinding)

            spellings = binding.occurrences.to_set(&:start_offset)
            Source::NodeWalker.each(binding.scope_node) { |each| return true if widening?(each, spellings) }
            false
          end

          def widening?(node, spellings)
            case node
            when Prism::CallNode then WIDENING_CALLS.include?(node.name) && spelled?(node.receiver, spellings)
            when Prism::SingletonClassNode then spelled?(node.expression, spellings)
            when Prism::DefNode then spelled?(node.receiver, spellings)
            else false
            end
          end

          def spelled?(node, spellings)
            node.is_a?(Prism::LocalVariableReadNode) && spellings.include?(node.location.start_offset)
          end
        end
        private_constant :Reading
      end
    end
  end
end
