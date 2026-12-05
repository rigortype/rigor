# frozen_string_literal: true

require "digest"

module Rigor
  module LanguageServer
    # #143 S4 (issue #3564) — what go to definition reads of each of the project's Ruby files, kept between requests
    # by the file's digest (`DefinitionProvider::CorpusFacts`). A file on disk is read again only when its size,
    # modification time or inode moves, and its facts are computed again only when its bytes' digest moves; an open
    # document is keyed by its buffer's digest.
    #
    # One per {ProjectContext}. The server answers requests on one thread, so the cache holds no lock.
    class CorpusCache
      Entry = Data.define(:stat, :digest, :facts)

      def initialize
        @disk = {}
        @buffers = {}
      end

      # The facts the block computes from the file's bytes, or nil for a file that cannot be read. `bytes` are an
      # open document's; nil reads the file.
      def facts(path, bytes = nil, &)
        bytes ? from_buffer(path, bytes, &) : from_disk(path, &)
      end

      private

      def from_buffer(path, bytes)
        digest = Digest::SHA256.hexdigest(bytes)
        entry = @buffers[path]
        return entry.facts if entry&.digest == digest

        facts = yield(bytes)
        @buffers[path] = Entry.new(stat: nil, digest: digest, facts: facts)
        facts
      end

      def from_disk(path)
        stat = stat_of(path)
        return nil if stat.nil?

        entry = @disk[path]
        return entry.facts if entry&.stat == stat

        bytes = File.read(path)
        digest = Digest::SHA256.hexdigest(bytes)
        facts = entry&.digest == digest ? entry.facts : yield(bytes)
        @disk[path] = Entry.new(stat: stat, digest: digest, facts: facts)
        facts
      rescue SystemCallError
        nil
      end

      def stat_of(path)
        stat = File.stat(path)
        [stat.size, stat.mtime.to_r, stat.ino].freeze
      rescue SystemCallError
        nil
      end
    end
  end
end
