# frozen_string_literal: true

module Rigor
  class Environment
    # Issue #4189 — which `data/core_overlay/` files are an `| ...` continuation of a method not every core declares,
    # and whether the core being loaded declares it. With no base method `InvalidOverloadMethodError` degrades the
    # whole class to `Dynamic[top]`, so {RbsLoader} loads such a file only where it has its base.
    #
    # The core is asked, not `RBS::VERSION`, because `core_root:` replaces the `rbs` gem's core (issue #2517). The
    # answer is a function of the core's files and the `rbs` version, both of which the env-cache key already digests.
    # Only the file upstream declares the method in is read: a core declaring it elsewhere goes without the overlay,
    # which loses the arm and breaks no class.
    module CoreContinuationOverlays
      # Overlay basename → `[core file, class, *instance methods]`. The file loads only where the core declares
      # every one of them: one missing base degrades the whole class.
      BASES = Ractor.make_shareable(
        {
          # Issue #1712 — `Range#%` first appears in rbs core at 3.6.
          "range_percent.rbs" => ["range.rbs", "Range", :%],
          # Issue #4200 — arguments rbs omits; `self.` names a singleton method.
          "ruby_vm_to_binary.rbs" => ["ruby_vm.rbs", "RubyVM::InstructionSequence", :to_binary],
          "ruby_vm_runtime_stats.rbs" => ["ruby_vm.rbs", "RubyVM::YJIT", :"self.runtime_stats"],
          # Issue #4189 — Ruby 4.1's methods, which rbs 4.4.0 declares more narrowly than CRuby behaves.
          "io_buffer_rbs44.rbs" => ["io/buffer.rbs", "IO::Buffer", :bit_count],
          # Issue #4198 — `nil` offsets and lengths, and `hexdump`'s arguments, on every rbs line.
          "io_buffer_offsets.rbs" => ["io/buffer.rbs", "IO::Buffer", :get_string, :clear, :hexdump],
          "proc_rbs44.rbs" => ["proc.rbs", "Proc", :refined],
          # Issue #4399 — `Ractor::Port#receive` `timeout:` on rbs < 4.4 where core declares `Ractor::Port`.
          "ractor_port_timeout.rbs" => ["ractor.rbs", "Ractor::Port", :receive],
          # Issue #4509 — returns rbs 4.3 made optional, and a parameter it narrowed.
          "io_pid.rbs" => ["io.rbs", "IO", :pid],
          # Issue #4516 — the four-argument form with a braced options Hash, which rbs declares as keywords only.
          "io_popen_options.rbs" => ["io.rbs", "IO", :"self.popen"],
          "system_call_error_errno.rbs" => ["errors.rbs", "SystemCallError", :errno],
          "thread_handle_interrupt.rbs" => ["thread.rbs", "Thread", :"self.handle_interrupt"],
          # Issue #4517 — the return rbs 4.3 made optional.
          "thread_native_thread_id.rbs" => ["thread.rbs", "Thread", :native_thread_id]
        }
      )
      private_constant :BASES

      # Issue #4399 — `Enumerator::Lazy` gained `= void` on its second type parameter in rbs 3.6.0. Reopening
      # with a mismatched parameter default raises `GenericParameterMismatchError`, so each twin loads only where
      # `core/enumerator.rbs` matches (`:default` = `Return = void`, `:required` = no default).
      LAZY_OVERLAYS = Ractor.make_shareable(
        {
          "enumerator_lazy_tap_each.rbs" => :default,
          "enumerator_lazy_tap_each_rbs35.rbs" => :required
        }
      )
      private_constant :LAZY_OVERLAYS

      module_function

      # @param path — a `data/core_overlay/` file.
      # @param core_root — the core directory the build loads, or nil when it loads none.
      # @return true when `path` continues no core method, or `core_root` declares every one it continues.
      def loads?(path, core_root)
        basename = path.basename.to_s
        expected_state = LAZY_OVERLAYS[basename]
        return lazy_return_default_state(core_root) == expected_state unless expected_state.nil?

        file, class_name, *method_names = BASES[basename]
        return true if file.nil?
        return false if core_root.nil?

        parsed = RbsLoader.parse_signature_file(core_root.join(file).to_s)
        !parsed.nil? && method_names.all? { |method_name| declares?(parsed.last, nil, class_name, method_name) }
      end

      def lazy_return_default_state(core_root)
        return nil if core_root.nil?

        parsed = RbsLoader.parse_signature_file(core_root.join("enumerator.rbs").to_s)
        return nil if parsed.nil?

        decl = find_class_decl(parsed.last, nil, "Enumerator::Lazy")
        return nil if decl.nil?

        decl.type_params[1]&.default_type.nil? ? :required : :default
      end
      private_class_method :lazy_return_default_state

      def find_class_decl(decls, namespace, class_name)
        decls.each do |decl|
          next unless decl.respond_to?(:members)

          name = decl.name.to_s
          full = namespace && !name.start_with?("::") ? "#{namespace}::#{name}" : name.delete_prefix("::")
          return decl if full == class_name

          nested = find_class_decl(decl.members, full, class_name)
          return nested unless nested.nil?
        end
        nil
      end
      private_class_method :find_class_decl

      # Whether `decls` hold a `def` of `class_name#method_name`.
      #
      # @param namespace — the name of the declaration `decls` are nested in, or nil at the top level.
      def declares?(decls, namespace, class_name, method_name)
        decls.any? do |decl|
          next false unless decl.respond_to?(:members)

          name = decl.name.to_s
          full = namespace && !name.start_with?("::") ? "#{namespace}::#{name}" : name.delete_prefix("::")
          next declares?(decl.members, full, class_name, method_name) unless full == class_name

          bare_name = method_name.to_s.delete_prefix("self.")
          decl.members.any? do |member|
            member.is_a?(::RBS::AST::Members::MethodDefinition) && member.name.to_s == bare_name &&
              (bare_name == method_name.to_s ? member.instance? : member.singleton?)
          end
        end
      end
      private_class_method :declares?
    end
  end
end
