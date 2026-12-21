# frozen_string_literal: true

require "prism"

require_relative "uri"
require_relative "buffer_resolution"
require_relative "line_index"
require_relative "../reflection/local_binding"
require_relative "definition_provider/files"
require_relative "definition_provider/syntactic_lane"
require_relative "definition_provider/typed_lane"

module Rigor
  module LanguageServer
    # Issues #3561, #3563 and #3564 (#143 S1, S3, S4) — answers `textDocument/definition`.
    #
    # - **Locals**, parameters and block parameters, by {Reflection::LocalBinding} over the buffer's Prism tree: no
    #   discovery fold and no typing.
    # - **The syntactic lane** ({SyntacticLane}): a constant naming a class or module, a `class` / `module` header's
    #   name, a `def`'s name, and an implicit-self call written in a `def` and outside every block. It reads the
    #   request's fold view and does not type the buffer.
    # - **The typed lane** ({TypedLane}): every other call, and a self call in a `def` discovery files under no
    #   owner. It types the buffer once, through the position-index cache's entry.
    #
    # The contract is `docs/internal-spec/language-server.md` § "Definition": a list of `Location`s, or of
    # `LocationLink`s for a client that declares `textDocument.definition.linkSupport`, or `null`; every `null` is
    # logged as one line naming its reason.
    class DefinitionProvider
      include BufferResolution

      # The reasons the provider can refuse with as of this slice; the closed list is the internal spec's.
      REASONS = (%i[no_target syntax_error buffer_unsynced implicit_local unknown_self opaque_receiver generated] +
                 Reflection::DefinitionAnswer::REASONS).freeze

      # @param log — receives one line per `null` answer. Defaults to the server's STDERR, which editors show in their
      #   server output.
      def initialize(buffer_table:, project_context:, log: ->(message) { warn "rigor-lsp: #{message}" })
        @buffer_table = buffer_table
        @project_context = project_context
        @log = log
      end

      # @param link_support — true when the client declares `textDocument.definition.linkSupport`.
      # @return an Array of LSP `Location` (or `LocationLink`) payloads, or nil.
      def provide(uri:, line:, character:, link_support: false)
        path, entry = buffer_for(uri)
        return refuse(:buffer_unsynced, uri) if entry.nil?

        return refuse(:syntax_error, uri) unless parses_cleanly?(path, entry)

        parse_result = @project_context.parse_for(path, entry)

        line_index = LineIndex.new(entry.bytes)
        offset = line_index.offset(line, character)
        return refuse(:no_target, uri) if offset.nil?

        binding = LocalBinding.at(parse_result.value, offset)
        return refuse(:implicit_local, uri) if binding == :implicit_local
        return local(binding, offset, uri, line_index, link_support) if binding

        target = Target.at(parse_result.value, offset)
        return refuse(:no_target, uri) if target.nil?

        files = Files.new(path: path, entry: entry, buffer_table: @buffer_table)
        sites(files, answer(target, path, entry, parse_result.value, files, offset),
              name_range(line_index, *target.origin), uri, link_support)
      end

      private

      LocalBinding = Reflection::LocalBinding
      private_constant :LocalBinding

      def local(binding, offset, uri, line_index, link_support)
        declaration = binding.declaration
        return refuse(:no_target, uri) if declaration.nil?

        target = name_range(line_index, declaration.start_offset, declaration.end_offset)
        return [{ uri: uri, range: target }] unless link_support

        origin = binding.occurrences.find do |occ|
          offset.between?(occ.start_offset, occ.end_offset)
        end
        location = declaration.node.location
        [{
          originSelectionRange: name_range(line_index, origin.start_offset, origin.end_offset),
          targetUri: uri,
          targetRange: name_range(line_index, location.start_offset, location.end_offset),
          targetSelectionRange: target
        }]
      end

      # The syntactic lane's answer, or the typed lane's for a call that lane does not answer.
      def answer(target, path, entry, root, files, offset)
        unless target.is_a?(Target::Call)
          found = SyntacticLane.new(path: path, entry: entry, root: root, files: files,
                                    project_context: @project_context).answer(target)
          return found if found
        end
        TypedLane.new(path: path, entry: entry, files: files, project_context: @project_context).answer(offset)
      end

      # Every site of the lane's answer as a location, each converted against the bytes the lane read it from.
      def sites(files, result, origin, uri, link_support)
        return refuse(result.reason, uri) if result.reason

        result.sites.map do |site|
          target_uri = files.uri_of(site.path)
          selection = files.position_range(site.path, site.selection)
          next { uri: target_uri, range: selection } unless link_support

          { originSelectionRange: origin, targetUri: target_uri,
            targetRange: files.position_range(site.path, site.range), targetSelectionRange: selection }
        end
      end

      def name_range(line_index, start_offset, end_offset)
        { start: line_index.position(start_offset), end: line_index.position(end_offset) }
      end

      def refuse(reason, uri)
        @log.call("definition: null (#{reason}) for #{uri}")
        nil
      end
    end
  end
end
