# frozen_string_literal: true

require "digest"

require_relative "../references/mixin_scan"

module Rigor
  module LanguageServer
    # The {References::MixinScan::Found} of every Ruby file of the corpus, kept between requests by the file's bytes
    # (their digest) and the Ruby they were parsed for. A scan is a function of those two alone, so nothing about the
    # world has to be checked before one is served: every request reads every file, and an edited one has another key.
    #
    # One per {ProjectContext}, so `rigor lsp` keeps it for the session and `rigor mcp` with the world it holds. The
    # server answers requests on one thread, so it holds no lock.
    class MixinScans
      def initialize
        @found = {}
      end

      # What each Ruby file `scanner` (a {References::OccurrenceScan}) lists opens, in its order. What is kept after
      # it is this corpus's scans and no other's, so the bytes a file held before an edit leave nothing behind.
      def of(scanner, ruby_version:)
        kept = {}
        all = []
        scanner.each_ruby_file do |_rel, bytes|
          key = [Digest::SHA256.digest(bytes), ruby_version].freeze
          all << (kept[key] ||= @found[key] || References::MixinScan.scan(bytes, ruby_version: ruby_version))
        end
        @found = kept
        all
      end
    end
  end
end
