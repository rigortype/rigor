# frozen_string_literal: true

require_relative "plugin/type_node_resolver"
require_relative "plugin/macro"
require_relative "plugin/template_unit"
require_relative "plugin/manifest"
require_relative "plugin/access_denied_error"
require_relative "plugin/trust_policy"
require_relative "plugin/io_boundary"
require_relative "plugin/fact_store"
require_relative "plugin/services"
require_relative "plugin/base"
require_relative "plugin/node_rule_walk"
require_relative "plugin/registry"
require_relative "plugin/load_error"
require_relative "plugin/box"
require_relative "plugin/isolation"
require_relative "plugin/inflector"
require_relative "plugin/first_party"

module Rigor
  module Plugin
    @registered = {}
    # ADR-88 WD4b — process-global map `gem name (String) => [plugin id, ...]`, recorded by the loader on a gem's
    # first `require`. A second in-process `Loader.load` of the same bare-string entry sees `require` return false
    # and an empty newly-registered delta; the loader then recovers the ids from this memo instead of failing with
    # "did not register any plugin". Populated by {.record_gem_registration}, read by {.ids_for_gem}. This is what
    # lets a second in-process analysis (the `--verify-incremental` oracle, the incremental subset re-analysis,
    # the LSP's re-loads) load the same plugins the first run did.
    #
    # Each id maps to the class it was registered to, so the memo can put a class back after
    # {.unregister!} empties the registry (see {.restore_gem_registration}). The memo outlives `unregister!`
    # because it records what the gem's `require` did, and a `require` cannot be undone (#3639).
    @gem_registrations = {}
    # #3639 — every named class ever passed to {.register}, kept across {.unregister!}. A gem required directly
    # (a spec's top-level `require`, before any loader ran) registered its classes with no memo entry; this is
    # what {.restore_gem_registration} attributes to the gem by where each class is defined.
    @named_registrations = []
    @mutex = Mutex.new

    class << self
      def register(plugin_class)
        unless plugin_class.is_a?(Class) && plugin_class < Base
          raise ArgumentError,
                "Rigor::Plugin.register expects a subclass of Rigor::Plugin::Base, got #{plugin_class.inspect}"
        end

        manifest = plugin_class.manifest
        @mutex.synchronize do
          existing = @registered[manifest.id]
          if existing && existing != plugin_class
            raise LoadError.new(
              "plugin id #{manifest.id.inspect} already registered to #{existing}, " \
              "cannot re-register to #{plugin_class}",
              plugin_ref: manifest.id
            )
          end

          @registered[manifest.id] = plugin_class
          @named_registrations << plugin_class if plugin_class.name && !@named_registrations.include?(plugin_class)
        end
        plugin_class
      end

      def registered_for(id)
        @mutex.synchronize { @registered[id.to_s] }
      end

      def registered
        @mutex.synchronize { @registered.dup.freeze }
      end

      # ADR-88 WD4b — remember, for a gem loaded for the first time this process, the plugin id(s) its
      # `require` registered. Idempotent (a repeated first-load records the same ids). See {@gem_registrations}.
      def record_gem_registration(gem_name, ids)
        return if gem_name.nil? || ids.nil? || ids.empty?

        @mutex.synchronize do
          @gem_registrations[gem_name.to_s] = ids.to_h { |id| [id.to_s, @registered[id.to_s]] }.freeze
        end
        nil
      end

      # ADR-88 WD4b — the plugin id(s) `gem_name` registered on its first in-process load, or `[]` when the gem
      # was never loaded this process. The loader consults this when a re-load's `require` no-ops and the
      # newly-registered delta is empty, so a bare-string plugin entry still resolves on the second load.
      def ids_for_gem(gem_name)
        @mutex.synchronize { @gem_registrations[gem_name.to_s]&.keys } || []
      end

      # #3639 — re-registers the classes `gem_name`'s `require` registered and {.unregister!} has since dropped,
      # and returns the ids that now resolve to those classes. The loader calls it when a re-load's `require`
      # no-ops and the newly-registered delta is empty, passing `loaded_from`, the file that `require` resolved
      # to; so the gem loads as it did the first time whatever an earlier `unregister!` did.
      #
      # The classes are the memo's when the loader recorded the gem's first load and they are still reachable by
      # name. When it did not (the gem was required directly, before any loader ran), or recorded only a spec's
      # fake, they are the registered classes defined under
      # `loaded_from`'s directory, the gem's `lib/`, and the memo records them. An id another class has taken
      # since is left to that class and omitted from the answer; an id recorded without a class (a spec
      # recording ids it never registered) is returned only when the registry holds it.
      def restore_gem_registration(gem_name, loaded_from)
        @mutex.synchronize do
          memo = trusted_memo(gem_name.to_s, loaded_from)
          memo.filter_map do |id, plugin_class|
            @registered[id] ||= plugin_class if plugin_class
            id if @registered.key?(id) && (plugin_class.nil? || @registered[id] == plugin_class)
          end
        end
      end

      # Empties the registry, or drops one id. The gem→id memo survives: it records what each gem's `require`
      # did, which this cannot undo, so a later {Loader} still resolves the gem (#3639).
      def unregister!(id = nil)
        @mutex.synchronize do
          if id.nil?
            @registered.clear
          else
            @registered.delete(id.to_s)
          end
        end
      end

      private

      # The memo entry for `gem_name`, keeping only the classes still reachable by name. A spec's fake (an
      # anonymous class, or a `stub_const` the example has since reset) can be recorded under a real gem's
      # name through an injected requirer, and must not be served once the real gem is loaded. When no
      # recorded class survives, the registered classes defined under the gem's `lib/` stand in and replace
      # the entry. Called under `@mutex`.
      def trusted_memo(gem_name, loaded_from)
        memo = (@gem_registrations[gem_name] || {}).select { |_, klass| klass.nil? || reachable_by_name?(klass) }
        return memo unless memo.values.compact.empty?

        scanned = registrations_defined_under(File.dirname(loaded_from))
        return memo if scanned.empty?

        @gem_registrations[gem_name] = scanned
      end

      def reachable_by_name?(klass)
        name = klass.name
        !name.nil? && Object.const_get(name).equal?(klass)
      rescue NameError
        false
      end

      # `id => class` for the classes in {@named_registrations} whose source file is under `dir`. Called under
      # `@mutex`. Both sides are compared as real paths: `require` records the path it was given while
      # `require_relative` records the real one, and the two differ under a symlinked directory (macOS's
      # `/tmp`). A class whose constant is gone (a spec's `stub_const` has been reset) answers no location.
      def registrations_defined_under(dir)
        prefix = "#{File.realpath(dir)}#{File::SEPARATOR}"
        @named_registrations.each_with_object({}) do |plugin_class, found|
          file = Object.const_source_location(plugin_class.name)&.first
          next if file.nil? || !File.realpath(file).start_with?(prefix)

          found[plugin_class.manifest.id] ||= plugin_class
        rescue NameError, SystemCallError
          next
        end.freeze
      rescue SystemCallError
        {}.freeze
      end
    end
  end
end

require_relative "plugin/loader"
