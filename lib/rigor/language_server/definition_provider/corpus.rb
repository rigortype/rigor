# frozen_string_literal: true

require "find"

require_relative "corpus_facts"
require_relative "../../reflection"
require_relative "../../reflection/definition_answer"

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
        OPAQUE = Source::ParameterEnvelope::OPAQUE
        UNANSWERED = %i[no_definer rbs_site_unavailable].freeze
        MODULE_MARK = Scope::DiscoveryIndex::ENVELOPE_MODULE_MARK
        private_constant :EXTENSIONS, :NAMES, :SCRIPT_DIRECTORIES, :PRUNED, :DYNAMIC, :OPAQUE, :UNANSWERED,
                         :MODULE_MARK

        # @param fold_paths — the paths the fold reads.
        # @param sites — the request's {Reflection::DefinitionSites}, which reads a project `self.new`
        #   ({#plain_class?}); nil reads every `Const.new` as one that may build a module.
        def initialize(project_context:, files:, fold_paths:, sites: nil)
          @project_context = project_context
          @files = files
          @fold_paths = fold_paths
          @sites = sites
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

        # #4178 — whether a file the fold does not read mixes one of `holders` (names, compared by their last
        # segment) in, or subclasses one: it may add an includer no table holds. True where a file cannot be read.
        def mixed_outside?(holders)
          facts = outside_facts
          return true if facts.include?(nil)

          names = holders.to_set { |holder| last(holder) }
          facts.any? do |file|
            file.mixins.any? { |mixin| names.include?(last(mixin.argument)) } ||
              file.decls.any? { |decl| names.include?(last(decl.superclass)) }
          end
        end

        # Whether a mixin the tables cannot place may put a definer of `name` on the chain of an object whose class's
        # chain, or a holder of it, names one of `classes`: a file mixes a module into an object no constant names
        # (any object), at the top level (`Object`), or into one of `classes` a module no source declares; or a hook
        # of a module or class mixes into one of `classes` a module that may define `name` ({#hook_defines?}).
        # `scope` is the request's seeded scope.
        def wild?(scope, classes, name)
          state = mixin_state(scope)
          return true if state == :anywhere

          names = classes.to_set { |each| last(each) }
          return true if state[:foreign].any? { |target| names.include?(last(target)) }

          state[:hooks].any? { |member, hook| names.include?(last(member)) && hook_defines?(hook, name, scope) }
        end

        private

        # `:anywhere` where a file cannot be read, mixes into an object no constant names, or mixes at the top level a
        # module no source declares; else `{foreign:, hooks:}`: the classes and modules a module no source declares is
        # mixed into, as spelled, and each hook mixin with each class or module it reaches ({#hook_members}).
        def mixin_state(scope)
          return @mixin_state if defined?(@mixin_state)

          @mixin_state = compute_state(scope)
        end

        def compute_state(scope)
          fold = @fold_paths.map { |path| facts_of(path) }
          outside = outside_facts
          all = fold + outside
          return :anywhere if unplaceable?(all, scope)

          declared = outside.flat_map(&:decls).map(&:name).grep(String).to_set
          foreign = checked(fold, outside, scope).reject { |mixin| resolved?(mixin, scope, declared) }
          return :anywhere if foreign.any? { |mixin| mixin.target.nil? }

          targets = foreign.map(&:target).uniq.freeze
          { foreign: targets, hooks: hook_members(all.flat_map(&:hooks), scope) }
        end

        # A file that cannot be read, a mixin into an object no constant names, or a call of a mixin's name on such an
        # object that passes a module.
        def unplaceable?(all, scope)
          all.include?(nil) || all.any? { |facts| facts.wild.positive? } ||
            !all.flat_map(&:instances).all? { |instance| plain_class?(instance, scope) }
        end

        # Whether `Const.new(…)` builds no module: `Const` is a project class with no project definer of a singleton
        # `new`, and no superclass on its chain is one the project does not declare (which may be `Module`).
        def plain_class?(instance, scope)
          candidates = instance.nesting.reverse.map { |outer| "#{outer}::#{instance.constant}" } << instance.constant
          owner = candidates.find { |candidate| Reflection.discovered_class?(candidate, scope: scope) }
          return false if owner.nil? || @sites.nil? || scope.parameter_envelopes_of(owner).key?(MODULE_MARK)

          # A project `self.new` may return anything, a module included (`ReceiverSource#exact_new?`'s test).
          new_answer = Reflection::DefinitionAnswer.for_method(owner, :new, [:singleton], scope: scope, sites: @sites)
          return false unless UNANSWERED.include?(new_answer.reason)

          chain = Scope::ResolutionChain.for(scope, owner, :instance, :methods)
          !chain.truncated? && chain.entries.none? do |entry|
            entry.external? && entry.superclass_edge && !(entry.candidates - %w[Object BasicObject]).empty?
          end
        end

        # Each hook mixin with each class or module it may land on: the hook's owner, which stands for a holder no
        # table names (a test file's subclass), and the project classes and modules that include, extend, prepend or
        # subclass it (its holders). A file the fold does not read that includes the
        # owner is read by {#open?}, whose closure joins it; a mixin no source declares, which may be the owner under
        # another name, already refuses every answer its target reaches. So the set is known wherever no mixin's
        # target is unknown, which {#compute_state} has already refused.
        def hook_members(hooks, scope)
          hooks.flat_map do |hook|
            holders = Reflection::DefinitionAnswer::Overrides.holders(hook.owner, :instance, scope)
            # The owner too: an answer that reaches it may be for a holder no table names (a test's subclass).
            [[hook.owner, hook], *holders.map { |owner, _| [owner, hook] }]
          end
        end

        # Whether the module a hook mixes in may define `name`: one RBS knows that declares it, a project module whose
        # instance chain records it, may define it under no literal name or holds an external entry that may, an
        # outside module that may ({#defines?}), and any module no source declares.
        def hook_defines?(hook, name, scope)
          argument = hook.argument == :self ? hook.owner : hook.argument
          return true unless argument.is_a?(String)

          candidates = hook.nesting.reverse.map { |outer| "#{outer}::#{argument}" } << argument
          project = candidates.find { |candidate| Reflection.discovered_class?(candidate, scope: scope) }
          return chain_defines?(project, name, scope) if project

          known = candidates.find { |candidate| Reflection.rbs_class_known?(candidate, scope: scope) }
          return !Scope::ResolutionChain::Relevance.external_lacks_on?(scope, [known], :instance, name) if known

          outside_defines?(argument, name)
        end

        def chain_defines?(owner, name, scope)
          chain = Scope::ResolutionChain.for(scope, owner, :instance, :methods)
          return true if chain.truncated?

          chain.entries.any? { |entry| entry_defines?(entry, name, scope) }
        end

        def entry_defines?(entry, name, scope)
          if entry.external?
            return !Scope::ResolutionChain::Relevance.external_lacks_on?(scope, entry.candidates, entry.side, name)
          end

          bucket = scope.parameter_envelopes_of(entry.name)
          Inference::DefinerCandidates.records?(scope, entry, name) ||
            Inference::DefinerCandidates.dynamic?(bucket, entry.side) || bucket[[entry.side, name]] == OPAQUE
        end

        def outside_defines?(argument, name)
          decls = outside_facts.flat_map(&:decls)
          declared = decls.filter_map { |decl| last(decl.name) }.to_set
          found = decls.select { |decl| decl.name == argument || decl.name.to_s.end_with?("::#{argument}") }
          found.empty? || found.any? { |decl| defines?(decl, name, declared) }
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

        # A file's facts; nil for one that cannot be read, and for an open document that does not parse, whose next
        # edit is unknown. A file on disk that does not parse has none: Ruby cannot load it.
        def facts_of(path)
          bytes = @files.buffer_bytes(path)
          version = @project_context.configuration.target_ruby
          facts = @project_context.corpus_cache.facts(path, bytes, version) { |read| CorpusFacts.read(read, version) }
          bytes && facts && !facts.parsed ? nil : facts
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
          File.binread(path, 200).to_s.match?(/\A#!.*\bruby\b/)
        rescue SystemCallError
          false
        end
      end
    end
  end
end
