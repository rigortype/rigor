# frozen_string_literal: true

module Rigor
  class Environment
    # The bullet lines a loader warning lists under its one-line summary: the first {RbsLoader::QUARANTINE_WARN_LIMIT}
    # entries, then "… and N more", so a broken generator's long list buries no signal. Shared by the loader's
    # warn-once messages.
    module WarningLines
      module_function

      # @param texts [Array<String>] one already-formatted entry per listed item
      # @return [Array<String>] the indented bullet lines, with the "… and N more" tail when the list is capped
      def bullets(texts)
        listed = texts.first(RbsLoader::QUARANTINE_WARN_LIMIT)
        lines = listed.map { |text| "    - #{text}" }
        more = texts.size - listed.size
        lines << "    … and #{more} more" if more.positive?
        lines
      end
    end
  end
end
