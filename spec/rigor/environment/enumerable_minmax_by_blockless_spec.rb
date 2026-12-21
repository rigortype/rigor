# frozen_string_literal: true

# `Enumerable#minmax_by` without a block answers an `Enumerator`.
#
# CRuby returns an `Enumerator` for a blockless `minmax_by` (`[1, 2].minmax_by.peek`
# is `1`), but upstream rbs declares the blockless overload with the block-taking
# answer (`() -> [ E?, E? ]`), so `r = [1, 2].minmax_by; r.peek` reported
# `call.undefined-method` on correct code. `data/core_overlay/enumerable.rbs`
# prepends the `Enumerator` arm.
#
# This file lives under `spec/rigor/environment` because that is what CI's "RBS
# compatibility (RBS 3.x and 4.x)" job runs. `minmax_by` is in rbs core on every supported
# release, so the overlay loads unconditionally.
require "spec_helper"

RSpec.describe "Enumerable#minmax_by blockless overload" do
  describe "the RBS definition" do
    let(:loader) { Rigor::Environment::RbsLoader.new(libraries: []) }

    # [from the overlay?, required positionals, optional positionals] per overload, in dispatch order.
    def minmax_by_overload_shapes
      loader.instance_method(class_name: "Enumerable", method_name: :minmax_by).defs.map do |definition|
        function = definition.type.type
        [
          definition.member.location.buffer.name.to_s.include?("data/core_overlay/"),
          function.required_positionals.size,
          function.optional_positionals.size
        ]
      end
    end

    # rbs unshifts a `| ...` continuation's overloads, so the overlay's blockless
    # `Enumerator` arm is tried before upstream's pair answer.
    it "tries the overlay's blockless overload before upstream's pair answer" do
      expect(minmax_by_overload_shapes).to eq(
        [[true, 0, 0], [false, 0, 0], [false, 0, 0]]
      )
    end

    # An `| ...` continuation with no base declaration raises `InvalidOverloadMethodError` and degrades the whole
    # module, and every includer's `minmax_by` with it, to `Dynamic[top]`.
    it "leaves Enumerable and its includers buildable" do
      %w[Enumerable Array Hash Range Struct Enumerator Enumerator::Lazy].each do |name|
        expect(loader.instance_definition(name)).not_to be_nil, "#{name} failed to build"
      end
    end
  end

  describe "inference", type: :runner do
    def error_lines(source)
      analyze(source).diagnostics.select { |diagnostic| diagnostic.severity == :error }.map do |diagnostic|
        [diagnostic.line, diagnostic.qualified_rule]
      end
    end

    # THE REPORTED HAZARD: `r.peek` is `1` at runtime.
    it "does not report undefined-method on a blockless minmax_by's peek" do
      expect(error_lines(<<~RUBY)).to be_empty
        r = [1, 2].minmax_by
        r.peek
      RUBY
    end

    # The paired control: the with-block form still answers the pair, so a peek on it still reports.
    it "still reports undefined-method on a with-block minmax_by's peek" do
      expect(error_lines(<<~RUBY)).to eq([[2, "call.undefined-method"]])
        r = [1, 2].minmax_by { |e| e }
        r.peek
      RUBY
    end
  end
end
