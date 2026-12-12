# frozen_string_literal: true

require "spec_helper"

class RigorMissedClauseSpecPlainPlugin < Rigor::Plugin::Base
  manifest(id: "missed-clause-spec-plain", version: "0.0.1")
end

class RigorMissedClauseSpecOpenPlugin < Rigor::Plugin::Base
  manifest(id: "missed-clause-spec-open", version: "0.0.1", open_receivers: ["Integer"])
end

class RigorMissedClauseSpecOwnerPlugin < Rigor::Plugin::Base
  manifest(id: "missed-clause-spec-owner", version: "0.0.1", owns_receivers: ["Numeric"])
end

# Issue #3773 S3 — what the miss of a marked `case` subject does at a clause. The tests Rigor reads are pinned as whole
# programs in spec/integration/optimistic_doubt_matrix_spec.rb; a plugin's classes need a registry, so they are here.
RSpec.describe Rigor::Inference::ExpressionTyper::MissedClause do
  # `nil` against `when Integer`, with one plugin loaded.
  def certainty(plugin)
    services = Rigor::Plugin::Services.new(reflection: Rigor::Reflection, type: Rigor::Type::Combinator,
                                           configuration: Rigor::Configuration.new)
    registry = Rigor::Plugin::Registry.new(plugins: [plugin.new(services: services)])
    environment = Rigor::Environment.new(rbs_loader: Rigor::Environment.default.rbs_loader, plugin_registry: registry)
    scope = Rigor::Scope.empty(environment: environment)
    node = Prism.parse("case v when Integer then 1 end", scopes: [[:v]]).value.statements.body.first
    described_class.certainty(node.predicate, node.conditions.first, scope, scope)
  end

  it "reads a class no plugin answers for" do
    expect(certainty(RigorMissedClauseSpecPlainPlugin)).to eq(:no)
  end

  it "does not read a class a plugin declares an open receiver" do
    expect(certainty(RigorMissedClauseSpecOpenPlugin)).to eq(:maybe)
  end

  it "does not read a subclass of one a plugin owns" do
    expect(certainty(RigorMissedClauseSpecOwnerPlugin)).to eq(:maybe)
  end
end
