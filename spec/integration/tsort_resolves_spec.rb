# frozen_string_literal: true

# Issue #1693 — `tsort` is a default gem on Ruby 4.0 and a bundled gem from Ruby 4.1. `DEFAULT_LIBRARIES` loads its
# signatures and `BundleSigDiscovery::SKIPPED_GEMS_BY_DEFAULT` leaves the gem's own out, so were rbs to drop the first,
# `TSort` would have none and every call through it would read as `Dynamic[top]` in silence. CI runs this on each Ruby
# Rigor supports daily and on a release pull request.

require "spec_helper"

RSpec.describe "TSort signatures (#1693)", type: :runner do
  it "resolves TSort's own methods, and reports one it does not have" do
    result = analyze(<<~RUBY)
      require "tsort"
      require "rigor/testing"
      include Rigor::Testing

      class Graph
        include TSort

        def tsort_each_node(&) = [1, 2].each(&)

        def tsort_each_child(_node, &) = [].each(&)
      end

      dump_type(Graph.new.tsort)
      TSort.no_such_method
    RUBY
    messages = result.diagnostics.map(&:message)

    expect(messages.grep(/\Adump_type: /)).to contain_exactly(a_string_starting_with("dump_type: Array["))
    expect(messages).to include(a_string_including("undefined method `no_such_method'"))
  end
end
