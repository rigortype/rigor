# frozen_string_literal: true

# `Range#step` / `Range#%` overlay arms (`data/core_overlay/range.rbs`, `range_percent.rbs`, issue #1712).
#
# Both files reopen `Range` with an `| ...` continuation, which raises `InvalidOverloadMethodError` and
# degrades all of `Range` to `Dynamic[top]` when the rbs line declares no base for it. rbs core declares
# `step` on every supported line but `%` only from 3.6, so `range_percent.rbs` is gated on `>= 3.6`.
#
# This file lives under `spec/rigor/environment` because that is what CI's "RBS compatibility (RBS 3.x)"
# job runs.
require "spec_helper"

RSpec.describe "Range#step and Range#% overlay arms across rbs lines" do
  let(:loader) { Rigor::Environment::RbsLoader.new(libraries: []) }

  def range_method(name)
    loader.instance_method(class_name: "Range", method_name: name)
  end

  def overlay_sources(method)
    method.defs.map { |definition| File.basename(definition.member.location.buffer.name.to_s) }
  end

  it "leaves Range's definition buildable" do
    expect(loader.instance_definition("Range")).not_to be_nil
  end

  it "prepends the step arms under which any explicit step yields untyped" do
    # rbs spells the class parameter `Elem` before 4.1 and `E` from 4.1 on; the overlay's is renamed to it.
    first = range_method(:step).method_types.first(6).map { |method_type| method_type.to_s.gsub(/\bElem\b/, "E") }
    expect(first).to eq(
      [
        "() -> ::Enumerator[E, self]",
        "() { (E element) -> void } -> self",
        "(::Numeric n) -> ::Enumerator[untyped, self]",
        "(::Numeric n) { (untyped element) -> void } -> self",
        "(::BasicObject? n) -> ::Enumerator[untyped, self]",
        "(::BasicObject? n) { (untyped element) -> void } -> self"
      ]
    )
  end

  percent_line = Gem::Version.new(RBS::VERSION) >= Gem::Version.new("3.6")

  it "prepends the % arms under which every step yields untyped", if: percent_line do
    expect(overlay_sources(range_method(:%))).to include("range_percent.rbs")
    expect(range_method(:%).method_types.first(4).map(&:to_s)).to eq(
      [
        "(::Numeric n) -> ::Enumerator[untyped, self]",
        "(::Numeric n) { (untyped element) -> void } -> self",
        "(::BasicObject? n) -> ::Enumerator[untyped, self]",
        "(::BasicObject? n) { (untyped element) -> void } -> self"
      ]
    )
  end

  it "skips range_percent.rbs where rbs core has no Range#% to continue", unless: percent_line do
    expect(range_method(:%)).to be_nil
  end
end
