# frozen_string_literal: true

module Rigor
  module Navigation
    # What a navigation command answers. `status` is `:ok`, `:refused` (`reason`) or `:ambiguous` (`candidates`);
    # `sites` are {Site}s, empty unless `:ok`. `overrides` is the {Overrides} limits where the answer added
    # overrides of a method, and nil otherwise. `listing` is the {Listing::Result} of an `:ok` references answer, or the
    # {Symbols::Result} of a symbols search.
    Answer = Data.define(:status, :reason, :candidates, :sites, :overrides, :listing) do
      def self.ok(sites, overrides: nil)
        new(status: :ok, reason: nil, candidates: [], sites: sites, overrides: overrides, listing: nil)
      end

      def self.listed(listing)
        new(status: :ok, reason: nil, candidates: [], sites: [], overrides: nil, listing: listing)
      end

      def self.refused(reason)
        new(status: :refused, reason: reason, candidates: [], sites: [], overrides: nil, listing: nil)
      end

      def self.ambiguous(candidates)
        new(status: :ambiguous, reason: nil, candidates: candidates, sites: [], overrides: nil, listing: nil)
      end
    end

    # What overrides added to an answer do not cover: only the configured files were read for them.
    # `includers_open` is true where something beyond the tables may mix a module in, false where nothing was found
    # that may, and nil for a target that is not a module's instance method. `outside_definers` is true where a file
    # the tables were not built from may define the name on a descendant.
    Overrides = Data.define(:includers_open, :outside_definers)

    # One site of an {Answer}. `path` is relative to the working directory, `line` and `column` (1-based, bytes) are
    # the name's, `mechanism` says how it was written, `source` is the line, cut to {Excerpt::WIDTH} characters
    # (`truncated`), and `caret` the 0-based character of the name's start in `source`.
    Site = Data.define(:path, :line, :column, :mechanism, :source, :truncated, :caret)
  end
end
