# frozen_string_literal: true

require "tmpdir"

# `neutral_cwd: true` runs each example of a group from an empty working directory of its own instead of the
# repository root.
#
# A run auto-detects the project's `sig/`, `Gemfile.lock` and `rbs_collection.lock.yaml` under the working directory,
# not under the checked project's config file (#3888). From the repository root, every run of a temporary project
# therefore loaded Rigor's own 809 project classes and its bundle's gem RBS: a cold one-file run took 11 s instead of
# 1.5 s, and `spec/rigor/cli_spec.rb` took 16 minutes of a CI worker. Tag a group whose examples check projects of
# their own and name no path relative to the repository root; an example that changes directory itself still can.
RSpec.configure do |config|
  config.around(:example, :neutral_cwd) do |example|
    Dir.mktmpdir("rigor-spec-cwd-") { |cwd| Dir.chdir(cwd) { example.run } }
  end
end
