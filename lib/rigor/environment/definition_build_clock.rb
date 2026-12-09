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
      SECONDS_KEY = :rigor_definition_build_seconds
      DEPTH_KEY = :rigor_definition_build_depth

      module_function

      # @return Float — the seconds this thread has spent in first-time definition builds so far.
      def seconds = Thread.current.thread_variable_get(SECONDS_KEY) || 0.0

      # Runs the block, adding its duration to {#seconds} unless it runs inside another measured build. The depth flag
      # is a frame: set around the outermost build and cleared on the way out.
      def measure
        return yield if Thread.current.thread_variable_get(DEPTH_KEY)

        Thread.current.thread_variable_set(DEPTH_KEY, true)
        began = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        begin
          yield
        ensure
          Thread.current.thread_variable_set(DEPTH_KEY, nil)
          spent = Process.clock_gettime(Process::CLOCK_MONOTONIC) - began
          Thread.current.thread_variable_set(SECONDS_KEY, seconds + spent)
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
