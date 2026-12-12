# frozen_string_literal: true

require "rbs"
require_relative "overload_reach_truth"

# ADR-140 WD2 (#3790, slice S2) — builds the method declarations the walk's specs read, and reads a `Reached` in the
# notation the specs compare. Not loaded with the suite: each spec requires it with the walk itself.
module OverloadReachWalk
  module_function

  # One RBS method whose overloads come from `declarations`: one source each, the later ones standing for `...`
  # overloading, so overloads of two sources belong to two declarations. The class has one type parameter, `Elem`.
  def definition(*declarations, annotations: [])
    defs = declarations.flat_map do |source|
      marks = annotations.map { |text| "%a(#{text}) " }.join
      _, _, decls = RBS::Parser.parse_signature("class Declares[Elem]\n  #{marks}def m: #{source}\nend\n")
      member = decls.first.members.first
      member.overloads.map do |overload|
        RBS::Definition::Method::TypeDef.new(type: overload.method_type, member: member, defined_in: nil,
                                             implemented_in: nil)
      end
    end
    method = RBS::Definition::Method.new(super_method: nil, defs: defs, accessibility: :public, alias_of: nil)
    # As `RBS::DefinitionBuilder` does: `new` ignores `annotations:`.
    method.annotations.concat(defs.flat_map { |type_def| type_def.member.annotations }.uniq)
    method
  end

  def environment
    @environment ||= Rigor::Environment.new(rbs_loader: ReachTruth.shared_loader)
  end

  # A call site with no block, keywords or splat, on a project with no source.
  def call(self_type: nil, instance_type: self_type, vars: {}, block: false, keywords: false, splats: nil,
           source: ReachTruth::NO_SOURCE)
    walk::Call.new(environment, self_type, instance_type, vars, block, keywords, splats, source)
  end

  # The walk under test; the mutant spec points it at an edited copy.
  def walk = Rigor::Inference::MethodDispatcher::OverloadReach

  def translate(type) = Rigor::Inference::RbsTypeTranslator.translate(type, alias_expander: ReachTruth.shared_loader)

  # `[[return source, verdict], …]`, a tie's returns joined with `&`.
  def arms(reached)
    reached.arms.map do |arm|
      [arm.overloads.map { |method_type| method_type.type.return_type.to_s }.join(" & "), arm.verdict]
    end
  end

  # WD3's return, `!` marking an optimistic one; nil when the call declines.
  def returned(reached)
    answer = reached.return_answer { |method_type, _| translate(method_type.type.return_type) }
    answer && "#{answer.type.describe}#{'!' if answer.optimistic}"
  end

  # WD3's block parameters; nil when nothing binds.
  def block_params(reached)
    answer = reached.block_answer do |method_type, _|
      block = method_type.block
      block && block.type.required_positionals.map { |param| translate(param.type) }
    end
    answer&.map(&:describe)
  end
end
