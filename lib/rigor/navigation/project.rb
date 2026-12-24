# frozen_string_literal: true

require_relative "../language_server/buffer_table"
require_relative "../language_server/project_context"
require_relative "../language_server/request_scope"
require_relative "../language_server/definition_provider"
require_relative "../language_server/references_provider"
require_relative "../reflection/definition_answer"
require_relative "../reflection/definition_sites"
require_relative "../references/reverse_ancestry"
require_relative "../references/occurrence_scan"
require_relative "../source/node_locator"
require_relative "../source/project_parse"
require_relative "answer"
require_relative "excerpt"
require_relative "listing"
require_relative "symbol_resolver"
require_relative "symbols"
require_relative "target"

module Rigor
  module Navigation
    # The disk-backed adapter in front of the language server's providers: the world `rigor lsp` builds, one
    # command's worth of it (or one held by {HeldWorld}), over the files as they are on disk. It opens a target
    # file into its own {LanguageServer::BufferTable}, converts a byte column to the protocol's UTF-16 one and
    # back, and answers {Answer}s.
    class Project
      # A position outside its file, or a file that cannot be read.
      class InputError < StandardError; end

      # @param root — the directory site paths are relative to.
      # @param held — a world an earlier project answered from ({HeldWorld}); nil builds one for this project.
      def initialize(configuration:, root: Dir.pwd, held: nil)
        @configuration = configuration
        @held = !held.nil?
        @context = held || LanguageServer::ProjectContext.new(configuration: configuration)
        @buffer_table = LanguageServer::BufferTable.new
        @root = real(root)
        @bytes = {}
      end

      # The sites that define `target` (a {Target::Position} or a {Target::Named}).
      #
      # @param overrides — for a method name, add the definitions in project descendants. A position is widened
      #   where the editor widens it, with or without it.
      # @raise InputError
      def definition(target, overrides: false)
        in_world do
          case target
          when Target::Position then at(target)
          else named(target, overrides)
          end
        end
      end

      # The declarations whose name contains `query` ({Symbols.search}), from the disk fold alone: no environment,
      # project scan or scope is built, and nothing is typed.
      #
      # @param page — {Symbols.search}'s `limit:` and `offset:`.
      def symbols(query, page: {})
        in_world do
          fold = @context.discovery_fold_for(nil)
          sites = Reflection::DefinitionSites.for_fold(fold, source: method(:bytes_of))
          Answer.listed(Symbols.search(sites, query, path_of: method(:relative), **page))
        end
      end

      # Every row the name ledger holds for the method `target` (a {Target::Position} on a `def` or a call, or a
      # {Target::Named} with a method), as {Listing.build} lays it out.
      #
      # @param deadline — seconds after which no further file is typed, or nil for no limit.
      # @param view — {Listing.build}'s budget and page.
      # @raise InputError
      def references(target, deadline: nil, view: {})
        in_world do
          case target
          when Target::Position then listed(ledger_at(target, deadline), view)
          else
            resolving(target) do |name, _view, _sites|
              found = references_provider.ledger_for_method(class_name: name, name: target.method_name,
                                                            side: target.side, deadline: deadline)
              listed(found, view)
            end
          end
        end
      end

      private

      def in_world
        configuration = @configuration
        # No spec can tell the two scopes below apart. The command (`with_configuration`) and the project context
        # each install the target around their own parses, and dropping this one changed no answer tried, under a
        # `target_ruby` whose grammar the newest Ruby rejects. The request scope memoises parses and releases them.
        Source::ProjectParse.with_target(configuration.target_ruby) do
          LanguageServer::RequestScope.run(configuration) do
            @context.catch_up(configuration) if @held
            yield
          end
        end
      end

      # The target's file opened as a buffer, and the protocol's uri, line and character of its place.
      def open_target(target)
        path = File.expand_path(target.file)
        bytes = read_target(path, target.file)
        line, character = position_of(bytes, target)
        uri = "file://#{path.gsub('%', '%25')}"
        @buffer_table.open(uri: uri, bytes: bytes, version: 1)
        { uri: uri, line: line, character: character }
      end

      def references_provider
        @references_provider ||= LanguageServer::ReferencesProvider.new(buffer_table: @buffer_table,
                                                                        project_context: @context, log: ->(_) {})
      end

      def ledger_at(target, deadline)
        references_provider.ledger_at(**open_target(target), deadline: deadline)
      end

      def listed(found, view)
        return Answer.refused(found.reason) if found.reason

        Answer.listed(Listing.build(found.ledger, path_of: ->(rel) { relative(File.join(found.root, rel)) },
                                                  bytes_of: found.bytes_of, **view))
      end

      def at(target)
        at = open_target(target)
        provider = LanguageServer::DefinitionProvider.new(buffer_table: @buffer_table, project_context: @context,
                                                          log: ->(_) {})
        found = provider.locate(**at)
        return Answer.refused(found.reason) if found.refused?

        Answer.ok(found.sites.map { |site| site_of(site, found.files.bytes_of(site.path)) })
      end

      def read_target(path, written)
        raise InputError, "no such file: #{written}" unless File.file?(path)

        File.binread(path).force_encoding(Encoding::UTF_8)
      rescue SystemCallError => e
        raise InputError, "cannot read #{written}: #{e.message}"
      end

      # The protocol's 0-based line and UTF-16 character of the target's 1-based line and byte column.
      def position_of(bytes, target)
        locator = Source::NodeLocator.new(source: bytes.b, root: nil)
        offset = locator.position_to_offset(target.line, target.column)
        index = LanguageServer::LineIndex.new(bytes)
        position = index.position(offset)
        unless position[:line] == target.line - 1 && offset <= bytes.bytesize
          raise InputError, "column #{target.column} is past the end of line #{target.line}"
        end

        [position[:line], position[:character]]
      rescue Source::NodeLocator::OutOfRangeError => e
        raise InputError, e.message
      end

      # A name resolves among the classes and modules the configured files declare and the constants they write; a
      # name only RBS or a gem declares is unknown.
      def named(target, overrides)
        resolving(target) { |name, view, sites| answer_for(name, target, view, sites, overrides) }
      end

      # Yields the one project name `target` names with the disk view and its sites, or answers why there is none.
      def resolving(target)
        view = @context.disk_fold_view
        sites = Reflection::DefinitionSites.for_fold(view.fold, source: method(:bytes_of))
        declared = sites.declared_names
        resolved = SymbolResolver.resolve(target.class_name, names: declared | sites.written_constant_names,
                                                             rooted: target.rooted)
        case resolved.status
        when :unknown then Answer.refused(:unknown_symbol)
        when :candidates then Answer.ambiguous(resolved.candidates.map { |name| spelled(name, target) })
        else
          # A method of a constant no file declares as a class or module (a value, `Al = Real`): the constant is
          # typed only where a reference to it is written.
          return Answer.refused(:opaque_receiver) if target.method_name && !declared.include?(resolved.name)

          yield(resolved.name, view, sites)
        end
      end

      def spelled(name, target)
        return name if target.method_name.nil?

        "#{name}#{target.side == :instance ? '#' : '.'}#{target.method_name}"
      end

      def answer_for(class_name, target, view, sites, overrides)
        return rendered(Reflection::DefinitionAnswer.for_declaration(class_name, sites: sites)) if
          target.method_name.nil?

        sides = [target.side]
        found = Reflection::DefinitionAnswer.for_method(class_name, target.method_name, sides, scope: view.scope,
                                                                                               sites: sites)
        return rendered(found) unless overrides && !found.refused?

        found = Reflection::DefinitionAnswer.with_descendants(found, class_name, target.method_name, sides,
                                                              scope: view.scope, sites: sites, open: nil)
        rendered(found, overrides: (override_limits(class_name, target, view, sites) unless found.refused?))
      end

      def rendered(found, overrides: nil)
        return Answer.refused(found.reason) if found.refused?

        Answer.ok(found.sites.map { |site| site_of(site, bytes_of(site.path)) }, overrides: overrides)
      end

      # What a widened answer does not cover ({Overrides}). The other Ruby files are read as the editor reads them
      # ({LanguageServer::DefinitionProvider::Corpus}); no site is listed from them.
      def override_limits(class_name, target, view, sites)
        files = LanguageServer::DefinitionProvider::Files.new(buffer_table: @buffer_table)
        corpus = LanguageServer::DefinitionProvider::Corpus.new(project_context: @context, files: files,
                                                                fold_paths: view.fold.bundles.keys, sites: sites)
        holders = Reflection::DefinitionAnswer.holder_names(class_name, [target.side], scope: view.scope)
        Overrides.new(includers_open: includers_open(class_name, target.side, view.scope, corpus, holders),
                      outside_definers: corpus.open?(target.method_name, holders))
      end

      # For a module's instance method, whether something beyond the tables may mix the module in: a mixin they
      # cannot place ({References::ReverseAncestry#open?}), or a file they were not built from that mixes it, or a
      # holder of it, in. Nil for a class and for a module's singleton side, which no includer takes.
      def includers_open(class_name, side, scope, corpus, holders)
        return nil unless side == :instance &&
                          scope.parameter_envelopes_of(class_name).key?(Scope::DiscoveryIndex::ENVELOPE_MODULE_MARK)

        corpus.mixed_outside?(holders) || unplaced_mixin?(class_name, scope)
      end

      def unplaced_mixin?(class_name, scope)
        version = @context.configuration.target_ruby
        found = []
        References::OccurrenceScan.new(real(@context.configuration.exclude_base), ruby_version: version)
                                  .each_ruby_file do |_rel, bytes|
          found << References::MixinScan.scan(bytes, ruby_version: version)
        end
        References::ReverseAncestry.new(scope, found).open?(class_name)
      end

      def bytes_of(path)
        @bytes[path] ||= File.read(path)
      rescue SystemCallError
        nil
      end

      def site_of(site, bytes)
        read = Excerpt.at(bytes, site.selection.first)
        Site.new(path: relative(site.path), line: read.line, column: read.column, mechanism: site.mechanism,
                 source: read.source, truncated: read.truncated, caret: read.caret)
      end

      def relative(path)
        Pathname.new(real(File.expand_path(path))).relative_path_from(Pathname.new(@root)).to_s
      end

      def real(path)
        File.realpath(path)
      rescue SystemCallError
        File.expand_path(path)
      end
    end
  end
end
