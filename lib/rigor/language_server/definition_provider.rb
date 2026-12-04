# frozen_string_literal: true

require "prism"

require_relative "uri"
require_relative "buffer_resolution"
require_relative "line_index"
require_relative "../reflection/local_binding"
require_relative "definition_provider/syntactic_lane"

module Rigor
  module LanguageServer
    # Issues #3561 and #3563 (#143 S1, S3) — answers `textDocument/definition`.
    #
    # - **Locals**, parameters and block parameters, by {Reflection::LocalBinding} over the buffer's Prism tree: no
    #   discovery fold and no typing.
    # - **The syntactic lane** ({SyntacticLane}): a constant naming a class or module, a `class` / `module` header's
    #   name, a `def`'s name, and an implicit-self call written in a `def` and outside every block. It reads the
    #   request's fold view and does not type the buffer.
    #
    # Every other target (an explicit receiver, a call in a block) answers `null` with the reason `no_target` until
    # the typed lane of #143 lands.
    #
    # The contract is `docs/internal-spec/language-server.md` § "Definition": a list of `Location`s, or of
    # `LocationLink`s for a client that declares `textDocument.definition.linkSupport`, or `null`; every `null` is
    # logged as one line naming its reason.
    class DefinitionProvider
      include BufferResolution

      # The reasons the provider can refuse with as of this slice; the closed list is the internal spec's.
      REASONS = (%i[no_target syntax_error buffer_unsynced implicit_local unknown_self] +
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

        parse_result = @project_context.parse_for(path, entry)
        return refuse(:syntax_error, uri) unless parse_result.errors.empty?

        line_index = LineIndex.new(entry.bytes)
        offset = line_index.offset(line, character)
        return refuse(:no_target, uri) if offset.nil?

        binding = LocalBinding.at(parse_result.value, offset)
        return refuse(:implicit_local, uri) if binding == :implicit_local
        return local(binding, offset, uri, line_index, link_support) if binding

        target = Target.at(parse_result.value, offset)
        return refuse(:no_target, uri) if target.nil?

        lane = SyntacticLane.new(path: path, entry: entry, root: parse_result.value, buffer_table: @buffer_table,
                                 project_context: @project_context)
        sites(lane, lane.answer(target), name_range(line_index, *target.origin), uri, link_support)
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

      # Every site of the lane's answer as a location, each converted against the bytes the lane read it from.
      def sites(lane, result, origin, uri, link_support)
        return refuse(result.reason, uri) if result.reason

        result.sites.map do |site|
          target_uri = lane.uri_of(site.path)
          selection = lane.position_range(site.path, site.selection)
          next { uri: target_uri, range: selection } unless link_support

          { originSelectionRange: origin, targetUri: target_uri,
            targetRange: lane.position_range(site.path, site.range), targetSelectionRange: selection }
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
