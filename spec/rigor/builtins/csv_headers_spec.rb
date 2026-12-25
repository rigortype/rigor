# frozen_string_literal: true

require "spec_helper"

# Issue #4307 — the shapes a source program does not easily produce. The readings and the answers in a real
# environment are `spec/integration/csv_headers_return_spec.rb`.
RSpec.describe Rigor::Builtins::CsvHeaders do
  # Neither shape says what `headers:` holds at run time, so neither is `off` without it.
  it "does not read off from an open shape or one with an optional key" do
    string = Rigor::Type::Combinator.nominal_of("String")
    [{ extra_keys: :open }, { optional_keys: [:col_sep] }].each do |policy|
      shape = Rigor::Type::Combinator.hash_shape_of({ col_sep: string }, **policy)
      expect(described_class.off?(args: [string, shape], call_node: nil)).to be(false)
    end
  end
end
