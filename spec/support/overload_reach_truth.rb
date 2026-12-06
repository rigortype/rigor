# frozen_string_literal: true

require "rbs"

# ADR-140 WD1 (#3790, slice S1) — the fixture and the Ruby-value truth `ParamOverlap`'s specs read. The RBS below
# declares the `ReachTruth` classes, and the Ruby classes of the same names are their values, so a verdict can be
# checked against `is_a?`, `==` and `respond_to?` (G-R). Slice S2 reuses {.takes?} for reached arms.
module ReachTruth
  RBS_SOURCE = <<~RBS
    module ReachTruth
      class Animal
      end

      class Dog < Animal
      end

      class Cat < Animal
      end

      class MyNum < Numeric
      end

      module Walker
      end

      class Uses
        def ghost: (Ghost) -> void
      end
    end
  RBS

  # The fixture's values: empty, as the RBS declares them.
  # rubocop:disable Lint/EmptyClass
  class Animal; end
  class Dog < Animal; end
  class Cat < Animal; end
  class MyNum < Numeric; end
  # rubocop:enable Lint/EmptyClass
  module Walker; end

  module_function

  # A loader over the fixture. The fixture is a project signature directory, not `virtual_rbs:`: the loader stubs
  # an undeclared referenced name (`Ghost`) only for project signatures, so a virtual file would leave it unstubbed.
  def loader(libraries: [])
    dir = fixture_dir
    Rigor::Environment::RbsLoader.new(libraries: libraries, signature_paths: [dir], project_signature_paths: [dir])
  end

  # One loader over the fixture for the whole spec process; the oracle only reads it.
  def shared_loader
    @shared_loader ||= loader
  end

  # One directory for the whole spec process, released with the suite (`SpecTmpdir.suite_lifetime`).
  def fixture_dir
    @fixture_dir ||= SpecTmpdir.suite_lifetime("reach-truth-").tap do |dir|
      File.write(File.join(dir, "reach_truth.rbs"), RBS_SOURCE)
    end
  end

  # The parameter type `Uses#ghost` declares: a reference to the stubbed name.
  def ghost_param(loader)
    loader.instance_method(class_name: "ReachTruth::Uses", method_name: :ghost)
          .method_types.first.type.required_positionals.first.type
  end

  # A parameter type; `variables` names the class type variables the source spells (`Elem`).
  def param(source, variables: []) = RBS::Parser.parse_type(source, variables: variables)

  # The parameter of a one-parameter method type, with the method type's type parameters.
  def method_param(source)
    method_type = RBS::Parser.parse_method_type(source)
    [method_type.type.required_positionals.first.type, method_type.type_params]
  end

  # Whether the RBS parameter type `rbs_type` takes the Ruby value `value`.
  def takes?(rbs_type, value, loader)
    case rbs_type
    when RBS::Types::Bases::Any, RBS::Types::Bases::Top, RBS::Types::Bases::Void then true
    when RBS::Types::Bases::Bottom then false
    when RBS::Types::Bases::Nil then value.nil?
    when RBS::Types::Bases::Bool then [true, false].include?(value)
    when RBS::Types::Literal then value.instance_of?(rbs_type.literal.class) && value == rbs_type.literal
    when RBS::Types::Optional then value.nil? || takes?(rbs_type.type, value, loader)
    when RBS::Types::Union then rbs_type.types.any? { |member| takes?(member, value, loader) }
    when RBS::Types::Alias then takes?(loader.expand_type_alias(rbs_type), value, loader)
    else takes_named?(rbs_type, value, loader)
    end
  end

  def takes_named?(rbs_type, value, loader)
    case rbs_type
    when RBS::Types::ClassInstance then value.is_a?(ruby_constant(rbs_type.name))
    when RBS::Types::ClassSingleton then value.is_a?(Module) && value <= ruby_constant(rbs_type.name)
    when RBS::Types::Interface
      loader.interface_method_names(rbs_type.name.to_s).all? { |member| value.respond_to?(member) }
    else raise ArgumentError, "no truth for #{rbs_type}"
    end
  end

  def ruby_constant(type_name) = Object.const_get(type_name.to_s.delete_prefix("::"))

  # G-R's truth for a parameter against a list of sample values.
  def truth(rbs_type, samples, loader)
    taken = samples.map { |value| takes?(rbs_type, value, loader) }
    return :all if taken.all?
    return :none if taken.none?

    :part
  end
end
