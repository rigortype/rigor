# frozen_string_literal: true

require "prism"

require_relative "files"
require_relative "target"
require_relative "syntactic_lane"
require_relative "receiver_source"
require_relative "corpus"
require_relative "../../type"
require_relative "../../inference/method_dispatcher"
require_relative "../../reflection/definition_answer"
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
      #   no class, or a union holding one; and for one whose value may come from where the typer reads only the
      #   static class ({ReceiverSource}: a method call but an exact `Foo.new`, a block parameter, an instance
      #   variable a project method writes from a call, a local a widening call reaches, a global variable).
      # - `unknown_self` for a call whose `self` the typer does not model: in a block it cannot prove runs under
      #   its caller's `self` (issue #316: `instance_exec` is indistinguishable from `each` without the callee), in a
      #   `def` written in such a block, in a `class << self` body (whose `self` is the singleton class, and a
      #   `Module` method answers there), at the top level, in a singleton `def` of an object. A receiver read from
      #   `self` there (`self`, an instance variable, an implicit-self call) is `self`'s too.
      # - `generated` for a member a plugin supplies (a model's column reader, an association): the tables do not
      #   hold it, so a project `def` of the name further up the chain is not what Ruby calls.
      class TypedLane
        Result = SyntacticLane::Result

        Sites = Reflection::DefinitionSites
        Answer = Reflection::DefinitionAnswer
        ReceiverPredicates = Analysis::CheckRules::ReceiverPredicates
        private_constant :Sites, :Answer, :ReceiverPredicates

        # A receiver whose value is read from `self`: an implicit-self call, `self`, an instance variable, `super`.
        SELF_READS = [Prism::SelfNode, Prism::InstanceVariableReadNode, Prism::SuperNode,
                      Prism::ForwardingSuperNode].freeze
        # Where `Foo.new` falls through to `initialize`, and `initialize` to the class's own sites: no project
        # definer answers.
        UNANSWERED = %i[no_definer rbs_site_unavailable].freeze
        # The types whose value is of exactly the class they name, and the receivers that name a class object.
        EXACT_TYPES = [Type::Constant, Type::Tuple, Type::HashShape].freeze
        CONSTANTS = [Prism::ConstantReadNode, Prism::ConstantPathNode].freeze
        # The frames that set `self` for the code in them.
        FRAMES = [Prism::DefNode, Prism::ClassNode, Prism::ModuleNode, Prism::SingletonClassNode].freeze
        # The visibilities a call on a receiver other than `self` does not reach: Ruby calls `method_missing`.
        HIDDEN = %i[private protected].freeze
        private_constant :SELF_READS, :UNANSWERED, :EXACT_TYPES, :CONSTANTS, :FRAMES, :HIDDEN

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

          fold_paths = position.fold.bundles.keys
          corpus = Corpus.new(project_context: @project_context, files: @files, fold_paths: fold_paths, sites: sites)
          source = ReceiverSource.new(root: root, index: position.index, scope: position.scope, sites: sites,
                                      files: @files, fold_paths: fold_paths)
          result(Reading.new(path: @path, position: position, sites: sites, nodes: path, call: target.node,
                             source: source, corpus: corpus).answer)
        end

        private

        def result(answer) = Result.new(**answer.to_h)

        # One answer: the `call` that ends `nodes` (the nodes from the root down to it), read against `position`.
        #
        # A member is one class the receiver may be, as `[class_name, sides, type]`: its name, the sides the call
        # reads it on, and the type it was read from.
        class Reading
          # @param source — the request's {ReceiverSource}; `corpus` its {Corpus}.
          def initialize(path:, position:, sites:, nodes:, call:, source:, corpus:)
            @path = path
            @root = position.parse_result.value
            @scope = position.scope
            @index = position.index
            @sites = sites
            @nodes = nodes
            @call = call
            @source = source
            @corpus = corpus
          end

          # The answer, refused where a project file may mix a module the tables cannot place into an object a member
          # is ({Corpus#wild?}).
          def answer
            self_call = @call.receiver.nil? || @call.receiver.is_a?(Prism::SelfNode)
            members = self_call ? self_members : receiver_members
            return members if members.is_a?(Answer::Answer)

            refined = SyntacticLane.refinement_test(@root, @call, @scope)
            answers = members.map { |class_name, sides, type| member_answer(class_name, sides, type, refined) }
            found = Answer.union(answers)
            return found if found.refused? || !wild?(members)

            Answer.refusal(self_call ? :unknown_self : :opaque_receiver)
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
            return Answer.refusal(:unknown_self) if self_read?(receiver_root(receiver)) && !self_known?
            return Answer.refusal(:opaque_receiver) if @source.opaque?(receiver)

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
            return Answer.refusal(:no_definer) if hidden?(class_name, sides)
            return new_answer(class_name, type, refined) if constructor?(sides)

            own = Answer.for_method(class_name, @call.name, sides, scope: @scope, sites: @sites, refined: refined)
            descendants(own, class_name, @call.name, sides, type)
          end

          # An answer widened by what a project subclass, includer or extender of `class_name` defines ahead of it,
          # where the receiver may be one: `self` (implicit or written), and a receiver whose value is not of exactly
          # its class. A constant is the class object it names, and a literal and an exact `Foo.new` an instance of
          # exactly `Foo`. Where the module's includers are beyond the tables, or a file the fold does not read may
          # define the name on one of the classes ({Corpus#open?}), `self` is `unknown_self` and a receiver
          # `opaque_receiver`.
          def descendants(answer, class_name, name, sides, type)
            receiver = @call.receiver
            return answer if !receiver.nil? && exact?(receiver, type)

            open = receiver.nil? || receiver.is_a?(Prism::SelfNode) ? :unknown_self : :opaque_receiver
            found = Answer.with_descendants(answer, class_name, name, sides, scope: @scope, sites: @sites, open: open)
            return found if found.refused?

            holders = Answer.holder_names(class_name, sides, scope: @scope)
            @corpus.open?(name, holders) ? Answer.refusal(open) : found
          end

          def exact?(receiver, type)
            EXACT_TYPES.any? { |kind| type.is_a?(kind) } || CONSTANTS.include?(receiver.class) ||
              @source.exact_new?(receiver)
          end

          def wild?(members)
            names = members.flat_map do |class_name, sides, _type|
              Answer.reached_names(class_name, sides, scope: @scope)
            end
            @corpus.wild?(@scope, names, @call.name)
          end

          # Whether the call has a receiver other than `self` and the method may be private or protected there:
          # the name is so on a project entry of the receiver's chain or on a project class or module that holds
          # it, or no entry of the chain defines it and a top-level `def` does (a private method of `Object`).
          # Ruby calls `method_missing` there, not the method.
          def hidden?(class_name, sides)
            receiver = @call.receiver
            return false if receiver.nil? || receiver.is_a?(Prism::SelfNode)

            sides.any? { |side| hidden_on?(class_name, side) }
          end

          def hidden_on?(class_name, side)
            name = @call.name
            chain = Scope::ResolutionChain.for(@scope, class_name, side, :methods)
            owners = chain.entries.reject(&:external?).map { |entry| [entry.name, entry.side] } +
                     Answer::Overrides.holders(class_name, side, @scope).map { |owner, _ahead| [owner, side] }
            return true if owners.uniq.any? do |owner, on|
              HIDDEN.include?(@scope.discovered_method_visibility(owner, name, singleton: on == :singleton))
            end

            @scope.top_level_def_for(name) &&
              Reflection.method_definers(class_name, name, kind: side, scope: @scope).candidate_set.hits.empty?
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
          # block may have run on another object (a `def` in an `included do` block lands on the includer); and the
          # call is not in a `class << self` body.
          def self_known?
            return false if @nodes[0...-1].rfind { |node| FRAMES.include?(node.class) }.is_a?(Prism::SingletonClassNode)

            [@call, *@nodes.grep(Prism::DefNode)].all? { |node| modelled_self?(@index[node]) }
          end

          # A scope whose `self` is the caller's own: no block mark, or the mark of a block proved to run under its
          # caller's `self` (`Scope::PRESERVED_BLOCK_SELF`), which is neither the opaque mark nor a walked one.
          def modelled_self?(scope)
            !scope.block_self_unknown? || (!scope.opaque_block_self? && !scope.walked_block_self_unknown?)
          end

          # The node a receiver's value is read from: past every call with a receiver, to the local, constant,
          # literal, `self` or receiverless call it starts at.
          def receiver_root(node)
            node = node.receiver while node.is_a?(Prism::CallNode) && node.receiver
            node
          end

          def self_read?(node) = SELF_READS.include?(node.class) || (node.is_a?(Prism::CallNode) && node.receiver.nil?)
        end
        private_constant :Reading
      end
    end
  end
end
