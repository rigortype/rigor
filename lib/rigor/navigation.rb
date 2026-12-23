# frozen_string_literal: true

require_relative "navigation/target"
require_relative "navigation/symbol_resolver"
require_relative "navigation/answer"
require_relative "navigation/excerpt"
require_relative "navigation/listing"
require_relative "navigation/symbols"
require_relative "navigation/project"

module Rigor
  # ADR-142 — the navigation commands an agent with no editor runs (`rigor definition`, `rigor references` and `rigor symbols`): the
  # target grammar, the symbol resolver, the disk-backed adapter over the language server's providers, and the answers
  # they give; `symbols` searches the discovery fold by name. No LSP type appears in this namespace's public interface. The contract is
  # `docs/internal-spec/navigation.md`.
  module Navigation
  end
end
