# frozen_string_literal: true

require "digest"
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

      # What {#locate} finds under a cursor. `sites` are {Reflection::DefinitionSites::Site}s (byte ranges) when
      # `reason` is nil, and empty otherwise; `reason` is one of the closed list. `origin` is the byte range of the
      # name under the cursor, `files` the request's {Files}, whose bytes the ranges are read from, and `uri` the
      # request's own URI for a local, whose site is in the request's buffer.
      Located = Data.define(:sites, :reason, :origin, :files, :local) do
        def refused? = !reason.nil?
      end

      # @param link_support — true when the client declares `textDocument.definition.linkSupport`.
      # @return an Array of LSP `Location` (or `LocationLink`) payloads, or nil.
      def provide(uri:, line:, character:, link_support: false)
        found = locate(uri: uri, line: line, character: character)
        return refuse(found.reason, uri) if found.refused?

        locations(found, uri, link_support)
      end

      # #4178 — the answer {#provide} renders, before it is turned into LSP payloads: what a disk-backed reader of
      # this provider (`rigor definition`) reads, so that both read one computation. It logs nothing.
      #
      # @return a {Located}.
      def locate(uri:, line:, character:)
        path, entry = buffer_for(uri)
        return unlocated(:buffer_unsynced) if entry.nil?

        return unlocated(:syntax_error) unless parses_cleanly?(path, entry)

        offset = LineIndex.new(entry.bytes).offset(line, character)
        return unlocated(:no_target) if offset.nil?

        read_at(path, entry, offset)
      end

      private

      LocalBinding = Reflection::LocalBinding
      private_constant :LocalBinding

      # What stands at byte `offset` of the parsed buffer.
      def read_at(path, entry, offset)
        parse_result = @project_context.parse_for(path, entry)
        files = Files.new(path: path, entry: entry, buffer_table: @buffer_table)
        binding = LocalBinding.at(parse_result.value, offset)
        return unlocated(:implicit_local) if binding == :implicit_local
        return local(binding, offset, path, entry, files) if binding

        target = Target.at(parse_result.value, offset)
        return unlocated(:no_target) if target.nil?

        result = answer(target, path, entry, parse_result.value, files, offset)
        return unlocated(result.reason) if result.reason

        Located.new(sites: result.sites, reason: nil, origin: target.origin, files: files, local: false)
      end

      def local(binding, offset, path, entry, files)
        declaration = binding.declaration
        return unlocated(:no_target) if declaration.nil?

        origin = binding.occurrences.find do |occ|
          offset.between?(occ.start_offset, occ.end_offset)
        end
        location = declaration.node.location
        site = Reflection::DefinitionSites::Site.new(
          path: path, digest: Digest::SHA256.hexdigest(entry.bytes),
          range: [location.start_offset, location.end_offset],
          selection: [declaration.start_offset, declaration.end_offset], mechanism: :local
        )
        Located.new(sites: [site], reason: nil, origin: [origin&.start_offset, origin&.end_offset], files: files,
                    local: true)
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

      # Every site found as a location, each converted against the bytes it was read from.
      def locations(found, uri, link_support)
        found.sites.map do |site|
          target_uri = found.local ? uri : found.files.uri_of(site.path)
          selection = found.files.position_range(site.path, site.selection)
          next { uri: target_uri, range: selection } unless link_support

          { originSelectionRange: found.files.position_range(found.files.request_path, found.origin),
            targetUri: target_uri, targetRange: found.files.position_range(site.path, site.range),
            targetSelectionRange: selection }
        end
      end

      def unlocated(reason) = Located.new(sites: [], reason: reason, origin: nil, files: nil, local: false)

      def refuse(reason, uri)
        @log.call("definition: null (#{reason}) for #{uri}")
        nil
      end
    end
  end
end
