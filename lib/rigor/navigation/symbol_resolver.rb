# frozen_string_literal: true

module Rigor
  module Navigation
    # ADR-113 WD3 — which project name a written one means. An exact qualified match wins. With none, every project
    # name whose trailing `::` segments equal the written name is a candidate, one as well as several: the caller
    # asks again with the printed name, and nothing is guessed. A name written with a leading `::` matches exactly or
    # not at all.
    module SymbolResolver
      # `status` is `:exact` (`name` is it), `:candidates` (`candidates`, sorted) or `:unknown`.
      Resolution = Data.define(:status, :name, :candidates)

      NONE = [].freeze
      private_constant :NONE

      module_function

      # @param name — the written name without a leading `::`.
      # @param names — the project's names, as the discovery fold keys them
      #   ({Reflection::DefinitionSites#declared_names}).
      def resolve(name, names:, rooted: false)
        return Resolution.new(status: :exact, name: name, candidates: NONE) if names.include?(name)

        suffix = "::#{name}"
        found = rooted ? NONE : names.select { |each| each.end_with?(suffix) }.uniq.sort
        Resolution.new(status: found.empty? ? :unknown : :candidates, name: nil, candidates: found)
      end
    end
  end
end
