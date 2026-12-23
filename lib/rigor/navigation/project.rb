# frozen_string_literal: true

require_relative "../language_server/buffer_table"
require_relative "../language_server/project_context"
require_relative "../language_server/request_scope"
require_relative "../language_server/definition_provider"
require_relative "../reflection/definition_answer"
require_relative "../reflection/definition_sites"
require_relative "../references/reverse_ancestry"
require_relative "../references/occurrence_scan"
require_relative "../source/node_locator"
require_relative "../source/project_parse"
require_relative "answer"
require_relative "excerpt"
require_relative "symbol_resolver"
require_relative "target"

module Rigor
  module Navigation
    # The disk-backed adapter in front of the language server's providers: the world `rigor lsp` builds, one
    # command's worth of it, over the files as they are on disk. It opens a target file into its own
    # {LanguageServer::BufferTable}, converts a byte column to the protocol's UTF-16 one and back, and answers
    # {Answer}s.
    class Project
      # A position outside its file, or a file that cannot be read.
      class InputError < StandardError; end

      # @param root — the directory site paths are relative to.
      def initialize(configuration:, root: Dir.pwd)
        @context = LanguageServer::ProjectContext.new(configuration: configuration)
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
        configuration = @context.configuration
        Source::ProjectParse.with_target(configuration.target_ruby) do
          LanguageServer::RequestScope.run(configuration) do
            case target
            when Target::Position then at(target)
            else named(target, overrides)
            end
          end
        end
      end

      private

      def at(target)
        path = File.expand_path(target.file)
        bytes = read_target(path, target.file)
        line, character = position_of(bytes, target)
        uri = "file://#{path.gsub('%', '%25')}"
        @buffer_table.open(uri: uri, bytes: bytes, version: 1)
        provider = LanguageServer::DefinitionProvider.new(buffer_table: @buffer_table, project_context: @context,
                                                          log: ->(_) {})
        found = provider.locate(uri: uri, line: line, character: character)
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

      def named(target, overrides)
        view = @context.disk_fold_view
        sites = Reflection::DefinitionSites.for_fold(view.fold, source: method(:bytes_of))
        resolved = SymbolResolver.resolve(target.class_name, names: names_for(target, view.scope, sites),
                                                             rooted: target.rooted)
        case resolved.status
        when :unknown then Answer.refused(:unknown_symbol)
        when :candidates then Answer.ambiguous(resolved.candidates.map { |name| spelled(name, target) })
        else answer_for(resolved.name, target, view.scope, sites, overrides)
        end
      end

      # The project's class and module names; and, for a target with no method, the written name itself where it is
      # a constant that holds a value, which the answer then refuses.
      def names_for(target, scope, sites)
        names = sites.declared_names
        return names unless target.method_name.nil? && Reflection.constant_type_for(target.class_name, scope: scope)

        names | [target.class_name]
      end

      def spelled(name, target)
        return name if target.method_name.nil?

        "#{name}#{target.side == :instance ? '#' : '.'}#{target.method_name}"
      end

      def answer_for(class_name, target, scope, sites, overrides)
        return rendered(Reflection::DefinitionAnswer.for_declaration(class_name, sites: sites)) if
          target.method_name.nil?

        sides = [target.side]
        found = Reflection::DefinitionAnswer.for_method(class_name, target.method_name, sides, scope: scope,
                                                                                               sites: sites)
        return rendered(found) unless overrides && !found.refused?

        found = Reflection::DefinitionAnswer.with_descendants(found, class_name, target.method_name, sides,
                                                              scope: scope, sites: sites, open: nil)
        rendered(found, includers_open: includers_open?(class_name, target.side, scope))
      end

      def rendered(found, includers_open: nil)
        return Answer.refused(found.reason) if found.refused?

        Answer.ok(found.sites.map { |site| site_of(site, bytes_of(site.path)) }, includers_open: includers_open)
      end

      # Whether a mixin the tables cannot place may include the module ({References::ReverseAncestry#open?}). False
      # for a class and for a module's singleton side, and nothing is scanned for them.
      def includers_open?(class_name, side, scope)
        return false unless side == :instance &&
                            scope.parameter_envelopes_of(class_name).key?(Scope::DiscoveryIndex::ENVELOPE_MODULE_MARK)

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
