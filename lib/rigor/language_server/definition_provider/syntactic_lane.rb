# frozen_string_literal: true

require "digest"

require_relative "../uri"
require_relative "../line_index"
require_relative "target"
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
      # One lane serves one request: the files it read are held for the conversion of their sites to positions,
      # so a position is always measured in the bytes its site was read from.
      class SyntacticLane
        # What {#answer} returns: `sites` to show (never empty), or the `reason` there is none. `tainted` and
        # `closed` are the answer's own ({Reflection::DefinitionAnswer::Answer}), for a census.
        Result = Data.define(:sites, :reason, :tainted, :closed)

        Sites = Reflection::DefinitionSites
        Answer = Reflection::DefinitionAnswer
        ReceiverPredicates = Analysis::CheckRules::ReceiverPredicates
        private_constant :Sites, :Answer, :ReceiverPredicates

        def initialize(path:, entry:, root:, buffer_table:, project_context:)
          @path = path
          @entry = entry
          @root = root
          @buffer_table = buffer_table
          @project_context = project_context
          @bytes = { path => entry.bytes }
          @from_disk = []
        end

        # @param target — a {Target} value.
        def answer(target)
          own = own_def(target)
          found = sites.reads?(@path) ? read(target) : Answer.refusal(:no_target)
          return Result.new(**found.to_h) if own.nil?

          others = found.sites.reject { |site| site.path == own.path && site.range == own.range }
          Result.new(**found.to_h, sites: [own, *others], reason: nil)
        end

        # The LSP position range of `range`, a byte range of `path` as this lane read it.
        def position_range(path, range)
          index = (@indexes ||= {})[path] ||= LineIndex.new(bytes_of(path), skip_bom: @from_disk.include?(path))
          start, finish = range
          { start: index.position(start), end: index.position(finish) }
        end

        # The URI of `path`: an open document's own, as the client spelled it (the request's buffer is one), else
        # the file's.
        def uri_of(path)
          open_documents.fetch(File.expand_path(path)) { Uri.from_path(File.expand_path(path)) }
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
          # A `def` discovery filed under no owner: the typed lane's, which this slice does not have.
          return Answer.refusal(:no_target) if key.nil?

          scope = view.scope
          Answer.for_method(key.owner, target.node.name, Answer.self_sides(key.owner, key.sides, scope: scope),
                            scope: scope, sites: sites, refined: refinement_test(target.node, scope))
        end

        # The refinement test for `call`, or nil where the buffer activates no refinement and no plugin declares
        # one: nothing can be in effect at the call, and the answer asks nothing.
        def refinement_test(call, scope)
          lexical = Analysis::CheckRules::LexicalMethodSites.new(@root)
          return nil if lexical.refinements.empty? && scope.declared_refinements.empty?

          ->(name, side) { ReceiverPredicates.refined_method_in_effect?(name, call, scope, side, lexical) }
        end

        def view = (@view ||= @project_context.fold_view_for(path: @path, bytes: @entry.bytes))

        def sites = (@sites ||= Sites.for_fold(view.fold, source: method(:bytes_of)))

        # The bytes to read `path` as, once per request: the buffer's, another open document's, else the file's.
        # Nil for a document the server could not keep in sync, and for a file that cannot be read.
        def bytes_of(path)
          return @bytes[path] if @bytes.key?(path)

          uri = open_documents[File.expand_path(path)]
          @bytes[path] = uri ? open_bytes(uri) : disk_bytes(path)
        end

        def open_bytes(uri) = @buffer_table.desynchronized?(uri) ? nil : @buffer_table[uri]&.bytes

        def disk_bytes(path)
          @from_disk << path
          File.read(path)
        rescue SystemCallError
          nil
        end

        def open_documents
          @open_documents ||= @buffer_table.uris.filter_map do |uri|
            path = Uri.to_path(uri)
            [File.expand_path(path), uri] if path
          end.to_h
        end
      end
    end
  end
end
