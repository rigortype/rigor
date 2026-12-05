# frozen_string_literal: true

require "spec_helper"
require_relative "../support/definition_typed_witness_fixtures"

# #143 S4 (issue #3564) — the typed lane's witness. Each fixture is asked end to end at one call through
# `LanguageServer::DefinitionProvider`, and a child Ruby runs the fixture under a `TracePoint` and reports the
# methods it enters from that call, in both worlds where a file reads `ENV["Q"]`. The answer holds every one of
# them, or it is `null` with the fixture's reason. A refusal fixture shows why the lane refuses: Ruby enters a
# method the receiver's type does not name.
RSpec.describe "definition witness (typed lane)" do
  DefinitionTypedWitnessFixtures::ALL.each do |each|
    it "#{each.id}: answers every method Ruby enters from the call, or null (#{each.expect})" do
      answer = DefinitionTypedWitness.answer(each)
      callees = DefinitionTypedWitness.ruby_callees(each)

      expect(callees).not_to be_empty
      if each.expect == :holds
        expect(DefinitionTypedWitness.verdict(answer, callees)).to eq(:holds)
      else
        expect(answer).to eq(each.expect)
      end
    end
  end

  # The refusals and the widening are not idle: in each of these fixtures Ruby enters a method other than the one
  # the receiver's type or the lexical `self` names (`subclass_override` enters two, so no single one names it).
  it "refuses or lists only where Ruby enters a method the static class does not name" do
    static = { "ty2_extend_local" => "a.rb:2", "ty2_singleton_def_local" => "a.rb:1", "rebinding_block" => "a.rb:3",
               "included_block_def" => "a.rb:6", "macro_ahead" => "a.rb:1", "subclass_override" => "nothing",
               "subclass_override_implicit" => "nothing", "unrecorded_includer" => "a.rb:2", "f2_call" => "nothing",
               "f2_ivar" => "nothing", "f2_local" => "nothing", "ty" => "nothing", "ty2_extend" => "a.rb:2",
               "new_dispatching" => "a.rb:3", "new_proxy" => "a.rb:4", "new_extended" => "a.rb:5",
               "dynamic_subclass" => "a.rb:2", "dynamic_subclass_ivar" => "nothing", "dynamic_includer" => "a.rb:2",
               "dynamic_redefinition" => "a.rb:2", "singleton_class_body" => "a.rb:3", "send_extend_local" => "a.rb:1",
               "extend_object_local" => "a.rb:1", "global_receiver" => "a.rb:1", "send_extend_ivar" => "a.rb:1",
               "private_explicit" => "a.rb:4" }
    static.merge!(DefinitionTypedReviewFixtures::F2_SHOW.keys.to_h { [it, "nothing"] })
    static.merge!("outside_two_levels" => "lib/tag.rb:3", "outside_support_module" => "lib/tag.rb:3",
                  "outside_rake_task" => "lib/tag.rb:3", "prepend_through_a_parameter" => "a.rb:1",
                  "extend_by_send_elsewhere" => "a.rb:5", "singleton_class_include_elsewhere" => "a.rb:5",
                  "constant_alias_extend_self" => "a.rb:7", "constant_alias_extend_local" => "a.rb:6",
                  "hook_outside_includer" => "lib/a.rb:8", "hook_send_include" => "a.rb:5",
                  "hook_outside_subclass" => "lib/base.rb:6", "new_returning_a_module" => "a.rb:3")

    callees = DefinitionTypedWitnessFixtures::ALL.select { |each| static.key?(each.id) }.to_h do |each|
      [each.id, DefinitionTypedWitness.ruby_callees(each)]
    end
    expect(callees).to all(satisfy { |id, found| found.size > 1 || !found.include?(static.fetch(id)) })
  end
end
