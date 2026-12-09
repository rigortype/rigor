# frozen_string_literal: true

module Rigor
  class Environment
    # Issue #3723 — the seconds an {RbsLoader} has spent building RBS definitions it had not built before. The loader
    # memoises each class's instance and singleton definition, so the clock runs only on the first lookup of a class,
    # which builds the definition and its ancestors. A request with a time budget (`LanguageServer::ReferencesProvider`)
    # reads {#definition_build_seconds} before and during its typing, and does not count the difference: a cold world
    # pays that cost once, and the next request does not pay it at all.
    #
    # Prepended to {RbsLoader}. The total and the nesting flag live in the loader's `@state`, beside its warn-once flags
    # and failure counters, so they are no typing state: typing writes them and never reads them. A nested build counts
    # once. A build another thread runs on the same loader counts too, which can only leave a request more time to
    # type.
    module DefinitionBuildClock
      # @return Float — the seconds this loader has spent in first-time definition builds so far.
      def definition_build_seconds = @state[:definition_build_seconds] || 0.0

      private

      def build_instance_definition(class_name) = measure_definition_build { super }

      def build_singleton_definition(class_name) = measure_definition_build { super }

      def measure_definition_build
        return yield if @state[:definition_build_measuring]

        @state[:definition_build_measuring] = true
        began = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        begin
          yield
        ensure
          @state[:definition_build_measuring] = nil
          spent = Process.clock_gettime(Process::CLOCK_MONOTONIC) - began
          @state[:definition_build_seconds] = definition_build_seconds + spent
        end
      end
    end
  end
end
