# frozen_string_literal: true

require_relative "../typing_state"
require_relative "../environment/member_consistency"

module Rigor
  module Inference
    # The analyzer process's own class for a name the analysed program or its RBS spells. {Acceptance} reads Ruby's
    # hierarchy through it.
    module HostClasses
      class << self
        # Resolves a class name taken from the analysed program without triggering `const_missing`
        # or executing a pending autoload.
        #
        # `const_defined?(part, false)` answers true for a REGISTERED-BUT-NOT-YET-TRIGGERED autoload,
        # so on its own it does not mean "already in memory" and `const_get` would execute the target
        # file inside the analyzer. `Module#autoload?` separates the two: it returns the registered
        # path while the autoload is pending and nil once it has run, so declining on it declines
        # exactly the dangerous case and still resolves a class genuinely loaded ([#680], [#689]).
        #
        # The rescue catches `StandardError`, `ScriptError` and `SystemExit`. `Interrupt`,
        # `SignalException` and `NoMemoryError` stay uncaught on purpose.
        #
        # A name RBS declares and this Ruby spells differently is looked up under Ruby's spelling.
        def resolve(name)
          return nil unless name.is_a?(::String)

          loaded_class(name) || loaded_class(host_name(name))
        end

        private

        # Allocates only when there is a prefix to strip: most names that are not loaded are the project's own.
        def host_name(name)
          name = name.delete_prefix("::") if name.start_with?("::")
          Environment::MemberConsistency::RbsProof::HOST_NAMES_OF_RBS_CLASSES[name]
        end

        def loaded_class(name)
          return nil if name.nil?

          parts = class_name_parts(name)
          return nil if parts.empty?

          mod = ::Object
          parts.each do |part|
            return nil unless mod.is_a?(::Module) && mod.const_defined?(part, false)
            return nil if mod.autoload?(part)

            mod = mod.const_get(part, false)
          end
          mod.is_a?(::Module) ? mod : nil
        rescue ::StandardError, ::ScriptError, ::SystemExit
          nil
        end

        # #775 — the split of a class name is a pure function of the string, and the subtype check asks it
        # twice per Nominal-vs-Nominal comparison (~370k times on the lib self-check) for the same few
        # hundred names. Only the split is memoised; the constant walk above still runs every time, so a
        # class loaded (or a spec constant removed) after the first ask is answered by the live tree.
        def class_name_parts(name)
          @class_name_parts[name] ||= name.delete_prefix("::").split("::").freeze
        end
      end
      @class_name_parts = {}
    end
  end
end
