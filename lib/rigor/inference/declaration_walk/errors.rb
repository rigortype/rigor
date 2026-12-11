# frozen_string_literal: true

module Rigor
  module Inference
    module DeclarationWalk
      # A failure of the walk's contract rather than of the file being walked: a shadow-harness divergence
      # ({Shadow::Divergence}) or a collector naming a variant no rule has ({UnknownVariant}). The discovery
      # passes attribute it to the file being walked ({ScopeIndexer::DiscoveryDefect}, issue #3712) so the
      # caller reports it instead of silently dropping the file from the project index — the runner rows it
      # as a run-level internal error, and its run-result cache path re-raises it rather than falling back
      # to an uncached run. In a file's own index the per-file rescue still
      # reports it as an error row on the file.
      class ContractError < StandardError; end

      # A collector's `VARIANTS` names a rule or a variant {RULE_VARIANTS} does not have.
      class UnknownVariant < ContractError; end
    end
  end
end
