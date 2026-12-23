# frozen_string_literal: true

module Rigor
  module Navigation
    # What a navigation command answers. `status` is `:ok`, `:refused` (`reason`) or `:ambiguous` (`candidates`);
    # `sites` are {Site}s, empty unless `:ok`. `includers_open` is true or false where the answer added overrides of
    # a method, and nil otherwise.
    Answer = Data.define(:status, :reason, :candidates, :sites, :includers_open) do
      def self.ok(sites, includers_open: nil)
        new(status: :ok, reason: nil, candidates: [], sites: sites, includers_open: includers_open)
      end

      def self.refused(reason)
        new(status: :refused, reason: reason, candidates: [], sites: [], includers_open: nil)
      end

      def self.ambiguous(candidates)
        new(status: :ambiguous, reason: nil, candidates: candidates, sites: [], includers_open: nil)
      end
    end

    # One site of an {Answer}. `path` is relative to the working directory, `line` and `column` (1-based, bytes) are
    # the name's, `mechanism` says how it was written, `source` is the line, cut to {Excerpt::WIDTH} characters
    # (`truncated`), and `caret` the 0-based character of the name's start in `source`.
    Site = Data.define(:path, :line, :column, :mechanism, :source, :truncated, :caret)
  end
end
