# frozen_string_literal: true

require "rbs"

module Rigor
  class Environment
    # Issue #4148 — a definition whose build asks for itself. A module's `singleton(T)` self type makes rbs build
    # `singleton(T)` while it builds the module, and `T` may lead back to it. rbs caches a definition only when its
    # build completes, so the second request starts over and the process runs out of stack.
    #
    # An `RBS::DefinitionError`, so every rescue of a definition-build failure catches it. Its message carries no
    # position or path, so it reads the same on a cold and a warm run.
    class RecursiveDefinitionError < ::RBS::DefinitionError
      # `side` is `:instance` or `:singleton`; `chain` is `[[side, type_name], …]`, first and last the same build.
      attr_reader :side, :type_name, :chain

      # @param through — `[[module_name, self_type_name], …]` for the links of the chain that pass through a
      #   mixed-in module's self type, which the chain itself does not name.
      def initialize(chain, through = [])
        @chain = chain
        @side, @type_name = chain.last
        links = chain.map { |link_side, name| link_side == :singleton ? "singleton(#{name})" : name.to_s }
        notes = through.map { |mixin, target| " (#{mixin} has the self type singleton(#{target}))" }.join
        super("definition of #{links.last} depends on itself: #{links.join(' -> ')}#{notes}")
      end
    end

    # The `RBS::DefinitionBuilder` every definition in Rigor is built through. It records which
    # `(side, class name)` builds are in progress and raises {RecursiveDefinitionError} for a build requested
    # while the same one is in progress. Every recursion in rbs's builder passes through {#build_instance} or
    # {#build_singleton}, and a finished build is cached, so a re-entry is exactly a build that cannot finish.
    #
    # The record is per fiber: the language server builds through one loader from several threads, and two of
    # them building one class is not a loop.
    class GuardedDefinitionBuilder < ::RBS::DefinitionBuilder
      def initialize(...)
        super
        @in_progress = {}.compare_by_identity
      end

      def build_instance(type_name)
        guarded(:instance, type_name) { super }
      end

      def build_singleton(type_name)
        guarded(:singleton, type_name) { super }
      end

      private

      def guarded(side, type_name)
        # rbs keys its caches by the normalised name, so an alias and its target are one build.
        build = [side, env.normalize_module_name(type_name)]
        fiber = Fiber.current
        stack = (@in_progress[fiber] ||= [])
        start = stack.index(build)
        if start
          chain = stack[start..] + [build]
          raise RecursiveDefinitionError.new(chain, mixins_between(chain))
        end

        stack.push(build)
        begin
          yield
        ensure
          # An exception must leave no mark, or the next build of this class reads as a loop.
          stack.pop
          @in_progress.delete(fiber) if stack.empty?
        end
      end

      # A link into `singleton(T)` comes from the link itself, a module with that self type, or else from a
      # module it mixes in. rbs has already built these ancestors on the way here.
      def mixins_between(chain)
        chain.each_cons(2).flat_map do |(side, name), (next_side, target)|
          next [] unless next_side == :singleton && !singleton_self_type?(name, target)

          ancestors = ancestor_builder.public_send(:"#{side}_ancestors", name).ancestors
          mixins = ancestors.grep(::RBS::Definition::Ancestor::Instance).map(&:name)
          mixins.select { |mixin| singleton_self_type?(mixin, target) }.map { |mixin| [mixin, target] }
        end
      end

      # A class has no self types, so only a module answers true.
      def singleton_self_type?(name, target)
        self_types = ancestor_builder.one_instance_ancestors(name).self_types || []
        self_types.grep(::RBS::Definition::Ancestor::Singleton).any? { |type| type.name == target }
      end
    end
  end
end
