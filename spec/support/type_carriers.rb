# frozen_string_literal: true

require "prism"

# ADR-116 WD14 I6 (#3487, slice M3): every `Rigor::Type` carrier is a `receiver_descriptor` arm or a
# `DECLINED_CARRIERS` row with a reason. The carriers are the classes the files `lib/rigor/type.rb` requires declare
# directly under `Rigor::Type`, read with Prism, less the ones that are not a type.
# Shared by `receiver_projection_spec.rb` and the ADR-140 `ParamOverlap` totality spec, which ties its argument rows
# to the same carriers and arms.
module ReceiverProjectionCarriers
  ROOT = File.expand_path("../..", __dir__)
  PROJECTION = "lib/rigor/inference/method_dispatcher/rbs_dispatch/receiver_projection.rb"
  NOT_CARRIERS = { "AcceptsResult" => "the answer `Type#accepts` gives, not a type" }.freeze

  module_function

  def nodes(path, &)
    found = []
    walk = lambda do |node|
      found << node if yield(node)
      node.compact_child_nodes.each { |child| walk.call(child) }
    end
    walk.call(Prism.parse(File.read(File.join(ROOT, path))).value)
    found
  end

  def carriers
    required = nodes("lib/rigor/type.rb") { |n| n.is_a?(Prism::CallNode) && n.name == :require_relative }
    paths = required.map { |call| "lib/rigor/#{call.arguments.arguments.first.unescaped}.rb" }
    names = paths.flat_map do |path|
      nodes(path) { |n| n.is_a?(Prism::ClassNode) && n.constant_path.is_a?(Prism::ConstantReadNode) }
        .map { |klass| klass.constant_path.slice }
    end
    (names - NOT_CARRIERS.keys).sort
  end

  # The carrier classes `receiver_descriptor`'s `case` names in its `when` clauses.
  def arms
    descriptor = nodes(PROJECTION) { |n| n.is_a?(Prism::DefNode) && n.name == :receiver_descriptor }.first
    descriptor.body.body.first.conditions.flat_map(&:conditions).map { |c| c.slice.delete_prefix("Type::") }
  end
end
