# frozen_string_literal: true

require "digest"

module Rigor
  module LanguageServer
    # #143 S4 (issue #3564) — what go to definition reads of each of the project's Ruby files, kept between requests
    # by the file's digest (`DefinitionProvider::CorpusFacts`). A file on disk is read again only when its size,
    # modification time, change time or inode moves, and its facts are computed again only when its bytes' digest
    # moves; an open document is keyed by its buffer's digest.
    #
    # One per {ProjectContext}. The server answers requests on one thread, so the cache holds no lock.
    class CorpusCache
      Entry = Data.define(:stat, :digest, :facts)

      def initialize
        @disk = {}
        @buffers = {}
      end

      # The facts the block computes from the file's bytes, or nil for a file that cannot be read. `bytes` are an
      # open document's; nil reads the file. `version` is the Ruby the facts were parsed for, part of the key.
      def facts(path, bytes = nil, version = nil, &)
        key = [path, version].freeze
        bytes ? from_buffer(key, bytes, &) : from_disk(key, &)
      end

      private

      def from_buffer(key, bytes)
        digest = Digest::SHA256.hexdigest(bytes)
        entry = @buffers[key]
        return entry.facts if entry&.digest == digest

        facts = yield(bytes)
        @buffers[key] = Entry.new(stat: nil, digest: digest, facts: facts)
        facts
      end

      def from_disk(key)
        path = key.first
        stat = stat_of(path)
        return nil if stat.nil?

        entry = @disk[key]
        return entry.facts if entry&.stat == stat

        bytes = File.read(path)
        digest = Digest::SHA256.hexdigest(bytes)
        facts = entry&.digest == digest ? entry.facts : yield(bytes)
        @disk[key] = Entry.new(stat: stat, digest: digest, facts: facts)
        facts
      rescue SystemCallError
        nil
      end

      def stat_of(path)
        stat = File.stat(path)
        # The change time too: a rewrite that keeps the size and restores the modification time still moves it.
        [stat.size, stat.mtime.to_r, stat.ctime.to_r, stat.ino].freeze
      rescue SystemCallError
        nil
      end
    end
  end
end
