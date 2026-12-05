# frozen_string_literal: true

require "digest"

require_relative "files"
require_relative "target"
require_relative "corpus"
require_relative "../../reflection/definition_answer"
require_relative "../../analysis/check_rules/lexical_method_sites"
require_relative "../../analysis/check_rules/receiver_predicates"

module Rigor
  module LanguageServer
    class DefinitionProvider
      # #143 S3 (issue #3563) — the lane that answers without typing the buffer: a constant naming a class or
      # module, a `class` / `module` header's name, a `def`'s name, and an implicit-self call written in a `def`
      # and outside every block. It reads the request's fold view ({ProjectContext#fold_view_for}): the seeded
      # scope for owners, the fold's bundles for sites, and never `ScopeIndexer.index`.
      #
      # One lane serves one request. It reads files through the request's {Files}, which the conversion of its
      # sites to positions reads too, so a position is always measured in the bytes its site was read from.
      class SyntacticLane
        # What {#answer} returns: `sites` to show (never empty), or the `reason` there is none. `tainted` and
        # `closed` are the answer's own ({Reflection::DefinitionAnswer::Answer}), for a census.
        Result = Data.define(:sites, :reason, :tainted, :closed)

        Sites = Reflection::DefinitionSites
        Answer = Reflection::DefinitionAnswer
        ReceiverPredicates = Analysis::CheckRules::ReceiverPredicates
        private_constant :Sites, :Answer, :ReceiverPredicates

        # @param files — the request's {Files}.
        # @param view — the fold view to read (`scope` and `fold`); nil reads the request's own
        #   ({ProjectContext#fold_view_for}) the first time the lane needs it.
        def initialize(path:, entry:, root:, files:, project_context:, view: nil)
          @path = path
          @entry = entry
          @root = root
          @files = files
          @project_context = project_context
          @view = view
        end

        # The refinement test for `call` in the tree under `root`, or nil where the buffer activates no refinement
        # and no plugin declares one: nothing can be in effect at the call, and the answer asks nothing.
        def self.refinement_test(root, call, scope)
          lexical = Analysis::CheckRules::LexicalMethodSites.new(root)
          return nil if lexical.refinements.empty? && scope.declared_refinements.empty?

          ->(name, side) { ReceiverPredicates.refined_method_in_effect?(name, call, scope, side, lexical) }
        end

        # @param target — a {Target} value.
        # @return a {Result}, or nil for a self call in a `def` discovery files under no owner, which is the typed
        #   lane's ({TypedLane}).
        def answer(target)
          own = own_def(target)
          found = sites.reads?(@path) ? read(target) : Answer.refusal(:no_target)
          return nil if found.nil?
          return Result.new(**found.to_h) if own.nil?

          others = found.sites.reject { |site| site.path == own.path && site.range == own.range }
          Result.new(**found.to_h, sites: [own, *others], reason: nil)
        end

        private

        def read(target)
          case target
          when Target::Constant then constant(target)
          when Target::Declaration then declaration(target)
          when Target::DefName then def_sites(target)
          when Target::SelfCall then self_call(target)
          else Answer.refusal(:no_target)
          end
        end

        # A `def`'s name always answers that `def`, read from the buffer itself.
        def own_def(target)
          return nil unless target.is_a?(Target::DefName)

          Sites::Site.new(path: @path, digest: Digest::SHA256.hexdigest(@entry.bytes), range: target.range,
                          selection: target.selection, mechanism: :def)
        end

        def constant(target)
          start, = target.origin
          place = target.foreign_self ? nil : sites.lexical_place(@path, start)
          return Answer.refusal(:unknown_self) if place.nil?
          return Answer.refusal(:site_unrecoverable) if target.singleton_scoped

          Answer.for_constant(target.name, scope: place.over(view.scope), sites: sites, rooted: target.rooted,
                                           buffer: @path)
        end

        # A constant write that creates no class or module is a value constant's, whose writes this slice does not
        # read.
        def declaration(target)
          name = sites.declared_name(@path, *target.range)
          name ? Answer.for_declaration(name, sites: sites) : Answer.refusal(:site_unrecoverable)
        end

        # The other `def`s of the key, where its site set is whole.
        def def_sites(target)
          key = sites.def_key(@path, *target.range)
          return Answer.refusal(:site_unrecoverable) if key.nil?

          Answer.for_key(key, scope: view.scope, sites: sites)
        end

        def self_call(target)
          key = sites.def_key(@path, *target.def_range)
          # A `def` discovery filed under no owner: the typed lane reads its `self` from the typed buffer.
          return nil if key.nil?

          scope = view.scope
          name = target.node.name
          sides = Answer.self_sides(key.owner, key.sides, scope: scope)
          refined = self.class.refinement_test(@root, target.node, scope)
          own = Answer.for_method(key.owner, name, sides, scope: scope, sites: sites, refined: refined)
          # `self` may be an instance of a subclass or includer of the `def`'s owner, a test file's among them.
          found = Answer.with_descendants(own, key.owner, name, sides, scope: scope, sites: sites, open: :unknown_self)
          found.refused? || !unplaced?(key.owner, name, sides, scope) ? found : Answer.refusal(:unknown_self)
        end

        # Whether code the tables do not place may define the name ahead of the owner's for `self`: a mixin
        # ({Corpus#wild?}) or a file the fold does not read ({Corpus#open?}).
        def unplaced?(owner, name, sides, scope)
          corpus.wild?(scope, Answer.reached_names(owner, sides, scope: scope), name) ||
            corpus.open?(name, Answer.holder_names(owner, sides, scope: scope))
        end

        def corpus
          @corpus ||= Corpus.new(project_context: @project_context, files: @files, fold_paths: view.fold.bundles.keys,
                                 sites: sites)
        end

        def view = (@view ||= @project_context.fold_view_for(path: @path, bytes: @entry.bytes))

        def sites = (@sites ||= Sites.for_fold(view.fold, source: @files.method(:bytes_of)))
      end
    end
  end
end
