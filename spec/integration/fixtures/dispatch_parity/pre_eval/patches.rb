# frozen_string_literal: true

# The parity fixture's `pre_eval:` file (#3570): a patch through a source ancestor, so the core-ancestor arm's
# `project_patched_through_ancestors?` declines `Leaf#key?`.
class Middle < Hash
  def key?(_key) = 42
end

# A conversion hook on an RBS ancestor of `ConvKid2`, so `array_conversion_free?` reads the `pre_eval:` table by owner.
class ConvBase2
  def to_ary = [1, 2]
end

# A patch on a class that includes an RBS mixin, so the mixin arm's `project_patched_through_ancestors?` declines.
class InclPatched
  def mix(*) = 1
end
