# frozen_string_literal: true

require_relative "../uri"
require_relative "../line_index"

module Rigor
  module LanguageServer
    class DefinitionProvider
      # #143 S4 (issue #3564) — the bytes one `textDocument/definition` request reads its sites from, shared by the
      # lanes that answer it: the request's buffer, another open document, else the file on disk, each read once
      # per request. A site's position is converted against the bytes it was read from, so the lane that read the
      # site and the conversion of its position hold the same {Files}.
      class Files
        # Without `path` and `entry` there is no request buffer: a reader of the files as they are on disk.
        def initialize(buffer_table:, path: nil, entry: nil)
          @buffer_table = buffer_table
          @bytes = path ? { path => entry.bytes } : {}
          @buffer_paths = [path].compact.freeze
          @from_disk = []
          @request_path = path
        end

        # The path of the request's own buffer.
        attr_reader :request_path

        # The LSP position range of `range`, a byte range of `path` as this request read it.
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

        # The bytes to read `path` as, once per request: the buffer's, another open document's, else the file's.
        # Nil for a document the server could not keep in sync, and for a file that cannot be read.
        def bytes_of(path)
          return @bytes[path] if @bytes.key?(path)

          uri = open_documents[File.expand_path(path)]
          @bytes[path] = uri ? open_bytes(uri) : disk_bytes(path)
        end

        # The bytes of the request's buffer or of another open document, without reading the disk; nil for any other
        # file.
        def buffer_bytes(path)
          return @bytes[path] if @buffer_paths.include?(path)

          uri = open_documents[File.expand_path(path)]
          uri ? open_bytes(uri) : nil
        end

        private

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
