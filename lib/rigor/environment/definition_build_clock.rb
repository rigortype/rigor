# frozen_string_literal: true

module Rigor
  class Environment
    # Issue #3723 — the seconds the current thread has spent building RBS definitions it had not built before. An
    # {RbsLoader} memoises each class's instance and singleton definition, so this clock runs only on the first
    # lookup of a class per loader. That lookup builds the definition and its ancestors. A request with a time budget
    # (`LanguageServer::ReferencesProvider`) reads the clock before and during its work and does not count the
    # difference: a cold world pays that cost once, and the next request would not pay it at all.
    #
    # The total is per thread, so another thread's builds never shorten a request's budget. Nested builds count once.
    module DefinitionBuildClock
      SECONDS = :rigor_definition_build_seconds
      DEPTH = :rigor_definition_build_depth

      module_function

      # @return Float — the seconds this thread has spent in first-time definition builds so far.
      def seconds = Thread.current.thread_variable_get(SECONDS) || 0.0

      # Runs the block, adding its duration to {#seconds} unless it runs inside another measured build.
      def measure
        thread = Thread.current
        return yield if thread.thread_variable_get(DEPTH)

        thread.thread_variable_set(DEPTH, true)
        began = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        begin
          yield
        ensure
          thread.thread_variable_set(DEPTH, nil)
          thread.thread_variable_set(SECONDS, seconds + Process.clock_gettime(Process::CLOCK_MONOTONIC) - began)
        end
      end

      # Prepended to {RbsLoader}: its two cache-miss builders run under {DefinitionBuildClock.measure}.
      module Measured
        private

        def build_instance_definition(class_name) = DefinitionBuildClock.measure { super }

        def build_singleton_definition(class_name) = DefinitionBuildClock.measure { super }
      end
    end
  end
end
