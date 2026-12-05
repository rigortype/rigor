# frozen_string_literal: true

require "find"

require_relative "corpus_facts"
require_relative "../../reflection"

module Rigor
  module LanguageServer
    class DefinitionProvider
      # #143 S4 (issue #3564) — the project's Ruby files as one request reads them for what the discovery tables
      # cannot say: the files the fold reads, and every other Ruby file under the configuration file's directory
      # (the working directory without one): `.rb`, `.rake`, `.ru`, `.gemspec` and `.thor` files, `Rakefile`,
      # `Gemfile`, and the files under `bin/` and `exe/` that start with a Ruby shebang, less `vendor/bundle`,
      # `.bundle`, `node_modules` and dot-directories. Each file's {CorpusFacts} come from the project context's
      # {CorpusCache}.
      #
      # - {#open?} — whether a file the fold does not read may define a method on an object a widened answer stands
      #   for: a class or module declared there that subclasses, includes, prepends or extends one of the answer's
      #   holders, transitively, with the modules such a class mixes in, defines the name, defines under no literal
      #   name, or mixes in a module no such file declares. A test's subclass of a project class, a support module
      #   one includes, a rake task's subclass.
      # - {#wild?} — whether any file mixes a module into an object no constant names (`x.extend(M)`,
      #   `base.include(M)`, `send(:extend, M)` on a local, `x.singleton_class.include(M)`, `M.extend_object(x)`), or
      #   mixes into a project class a module no source declares and RBS does not know (`L = Loud; extend(L)`, a
      #   `const_set` alias). Either may put a method ahead of any project class's: every typed and widened answer
      #   refuses.
      #
      # A file that cannot be read answers yes to both.
      class Corpus
        EXTENSIONS = %w[.rb .rake .ru .gemspec .thor].to_set.freeze
        NAMES = %w[Rakefile Gemfile].to_set.freeze
        SCRIPT_DIRECTORIES = %w[bin exe].freeze
        PRUNED = %w[node_modules].to_set.freeze
        # The defining calls whose name the file may not spell, and the hook that answers any name.
        DYNAMIC = /\b(?:define_method|alias_method|method_missing|class_eval|module_eval|class_exec|module_exec|
                     instance_eval|instance_exec|define_singleton_method|send|public_send|__send__|delegate|
                     def_delegators?|def_instance_delegators?)\b|\battr_(?:reader|writer|accessor)\s*\(?\s*\*/x
        private_constant :EXTENSIONS, :NAMES, :SCRIPT_DIRECTORIES, :PRUNED, :DYNAMIC

        # @param fold_paths — the paths the fold reads.
        def initialize(project_context:, files:, fold_paths:)
          @project_context = project_context
          @files = files
          @fold_paths = fold_paths
          @resolved = {}
        end

        # Whether a file the fold does not read may define `name` on a class that holds one of `holders` (names).
        def open?(name, holders)
          facts = outside_facts
          return true if facts.include?(nil)

          decls = facts.flat_map(&:decls)
          declared = decls.filter_map { |decl| last(decl.name) }.to_set
          closure(holders, decls).any? { |decl| defines?(decl, name, declared) }
        end

        # Whether a mixin the tables cannot place may stand on the chain of an object whose class's chain, or a holder
        # of it, names one of `classes`: a file mixes a module into an object no constant names (any object), at the
        # top level (`Object`), or into one of `classes` a module no source declares. `scope` is the request's seeded
        # scope.
        def wild?(scope, classes)
          targets = foreign_targets(scope)
          return true if targets == :anywhere

          names = classes.to_set { |name| last(name) }
          targets.any? { |target| names.include?(last(target)) }
        end

        private

        # `:anywhere` where a file cannot be read, mixes into an object no constant names, or mixes at the top level a
        # module no source declares; else the classes and modules such a module is mixed into, as spelled.
        def foreign_targets(scope)
          return @foreign_targets if defined?(@foreign_targets)

          @foreign_targets = compute_targets(scope)
        end

        def compute_targets(scope)
          fold = @fold_paths.map { |path| facts_of(path) }
          outside = outside_facts
          all = fold + outside
          return :anywhere if all.include?(nil) || all.any? { |facts| facts.wild.positive? }

          declared = outside.flat_map(&:decls).map(&:name).grep(String).to_set
          foreign = checked(fold, outside, scope).reject { |mixin| resolved?(mixin, scope, declared) }
          foreign.any? { |mixin| mixin.target.nil? } ? :anywhere : foreign.map(&:target).uniq.freeze
        end

        # The mixins whose target is a project class: every one a file the fold reads writes, and those another
        # file writes at the top level (into `Object`) or into a class or module the tables hold.
        def checked(fold, outside, scope)
          fold.flat_map(&:mixins) + outside.flat_map(&:mixins).select do |mixin|
            target = mixin.target
            target.nil? || (target.is_a?(String) && Reflection.discovered_class?(target, scope: scope))
          end
        end

        # A mixin's argument names `self`, a class or module a project file declares, or one RBS knows, under one of
        # the spellings its nesting allows.
        def resolved?(mixin, scope, declared)
          argument = mixin.argument
          return true if argument == :self
          return false unless argument.is_a?(String)

          key = [argument, mixin.nesting]
          @resolved[key] = known?(argument, mixin.nesting, scope, declared) unless @resolved.key?(key)
          @resolved[key]
        end

        def known?(argument, nesting, scope, declared)
          candidates = nesting.reverse.map { |outer| "#{outer}::#{argument}" } << argument
          return true if candidates.any? { |candidate| Reflection.discovered_class?(candidate, scope: scope) }
          return true if candidates.any? { |candidate| Reflection.rbs_class_known?(candidate, scope: scope) }

          declared.any? { |name| name == argument || name.end_with?("::#{argument}") }
        end

        # The declarations joined to `holders`: those whose name, superclass or a mixin names a holder, and the
        # modules a joined declaration mixes in, to a fixpoint. Names are compared by their last segment.
        def closure(holders, decls)
          names = holders.to_set { |holder| last(holder) }
          joined = Set.new.compare_by_identity
          loop do
            added = decls.reject { |decl| joined.include?(decl) }.select { |decl| holds?(decl, names) }
            break joined if added.empty?

            added.each do |decl|
              joined << decl
              names << last(decl.name) if decl.name.is_a?(String)
              decl.mixins.each { |mixin| names << last(mixin.argument) if mixin.argument.is_a?(String) }
            end
          end
        end

        def holds?(decl, names)
          names.include?(last(decl.name)) || names.include?(last(decl.superclass)) ||
            decl.mixins.any? { |mixin| names.include?(last(mixin.argument)) }
        end

        # Whether a joined declaration may define `name`: its text spells it, defines under no literal name, or it
        # mixes in a module no file outside the fold declares.
        def defines?(decl, name, declared)
          text = decl.text
          text.match?(name_pattern(name)) || text.match?(DYNAMIC) ||
            decl.mixins.any? { |mixin| mixin.argument != :self && !declared.include?(last(mixin.argument)) }
        end

        def name_pattern(name)
          word = name.to_s.delete_suffix("=")
          return Regexp.new(Regexp.escape(word)) unless word.match?(/\A\w+[?!]?\z/)

          /(?<![\w@$])#{Regexp.escape(word)}(?!\w)/
        end

        def last(name) = name.is_a?(String) ? name.split("::").last : nil

        def outside_facts = (@outside_facts ||= outside_paths.map { |path| facts_of(path) })

        def facts_of(path)
          @project_context.corpus_cache.facts(path, @files.buffer_bytes(path)) { |bytes| CorpusFacts.read(bytes) }
        end

        def outside_paths
          read = @fold_paths.to_set { |path| File.expand_path(path) }
          base = File.expand_path(@project_context.configuration.exclude_base)
          ruby_files(base).reject { |path| read.include?(path) }
        end

        def ruby_files(base)
          found = []
          Find.find(base) do |path|
            next unless File.file?(path) || prune?(path, base)
            next Find.prune if File.directory?(path)

            found << path if ruby_file?(path, base)
          end
          found
        end

        def prune?(path, base)
          return false if path == base || !File.directory?(path)

          name = File.basename(path)
          name.start_with?(".") || PRUNED.include?(name) || path.end_with?("/vendor/bundle")
        end

        def ruby_file?(path, base)
          name = File.basename(path)
          return true if EXTENSIONS.include?(File.extname(name)) || NAMES.include?(name)
          return false unless File.extname(name).empty?

          directory = File.dirname(path).delete_prefix("#{base}/")
          SCRIPT_DIRECTORIES.include?(directory) && shebang?(path)
        end

        def shebang?(path)
          File.open(path, "rb") { |file| file.readline(200).match?(/\A#!.*\bruby\b/) }
        rescue SystemCallError, EOFError
          false
        end
      end
    end
  end
end
