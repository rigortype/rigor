# frozen_string_literal: true

# The parity fixture's `pre_eval:` file (#3570): a patch through a source ancestor, so the core-ancestor arm's
# `project_patched_through_ancestors?` declines `Leaf#key?`.
class Middle < Hash
  def key?(_key) = 42
end
