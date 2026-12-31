# frozen_string_literal: true

require "rbs"
require "rigor/cache/engine_source"

# Process-level reuse of what the suite reads from trees no example writes to: the engine's own source and the
# RBS signatures the installed gems and Rigor ship. For the spec suite only.
#
# `RbsEnvMemo` reuses a whole environment when every input matches, which an example that writes its `sig/` into
# its own tmpdir never does: the absolute path is an input on purpose (#2121). Each of those examples therefore
# re-read and re-parsed some hundreds of core, stdlib, gem and vendored `.rbs` files to build an environment that
# differs from its neighbour's in one small project file. In `nested_toplevel_include_spec.rb` 89 % of the file's
# time was environment builds, over 40 % of that the re-read of the shipped signatures.
#
# == Why sharing is safe
#
# - Only a directory under one of {ROOTS} is reused, so a tmpdir, a fixture gem or a relocated engine root is
#   read every time. Nothing in the suite writes under those roots.
# - What is shared is the parse (`RBS::Buffer` and declarations), never an environment. The build inserts
#   the declarations into entries of its own, and `resolve_type_names` answers new declarations.
#
# `RIGOR_SPEC_NO_ENV_MEMO=1` switches this off with `RbsEnvMemo`: the suite must be green both ways.
module ShippedTreeMemo
  REPO_ROOT = File.expand_path("../..", __dir__)
  ROOTS = [
    *Gem.path.map { |path| File.join(path, "gems") },
    File.join(REPO_ROOT, "data"),
    File.join(REPO_ROOT, "plugins")
  ].flat_map { |path| [path, File.exist?(path) ? File.realpath(path) : path] }.uniq.map { |path| "#{path}/" }.freeze

  class << self
    # Off inside a non-main Ractor, which may not read a module's unshareable state, as `RbsEnvMemo` is.
    def enabled? = Ractor.main? && !ENV["RIGOR_SPEC_NO_ENV_MEMO"]

    def shipped?(path) = File.expand_path(path.to_s).start_with?(*ROOTS)

    # @return `[path, buffer, declarations, directives]` for each signature file under `dir`, as
    #   `RBS::EnvironmentLoader#each_signature` reads it.
    def signatures(dir, skip_hidden:)
      return parse(dir, skip_hidden) unless shipped?(dir)

      (@signatures ||= {})[[dir.to_s, skip_hidden]] ||= parse(dir, skip_hidden)
    end

    # The digest of this checkout's own source, which an example's stub of `EngineSource.root` never asks for.
    def engine_digest = @engine_digest ||= yield

    private

    def parse(dir, skip_hidden)
      signatures = []
      RBS::FileFinder.each_file(dir, skip_hidden: skip_hidden) do |path|
        buffer = RBS::Buffer.new(name: path, content: path.read(encoding: "UTF-8"))
        _, directives, declarations = RBS::Parser.parse_signature(buffer)
        signatures << [path, buffer, declarations, directives]
      end
      signatures
    end
  end

  # `RBS::EnvironmentLoader#each_signature` with each directory's files taken from the memo.
  module Signatures
    def each_signature
      return super unless block_given? && ShippedTreeMemo.enabled?

      seen = Set.new
      each_dir do |source, dir|
        ShippedTreeMemo.signatures(dir, skip_hidden: !source.is_a?(Pathname)).each do |path, *parsed|
          yield source, path, *parsed if seen.add?(path)
        end
      end
    end
  end

  # `reset_process_identity!` runs before every example (`spec_helper`), so without this each example that
  # analyses anything digests the engine's whole source tree again.
  module EngineDigest
    def digest_tree(root)
      return super unless root == ShippedTreeMemo::REPO_ROOT && ShippedTreeMemo.enabled?

      ShippedTreeMemo.engine_digest { super }
    end
  end
end

RBS::EnvironmentLoader.prepend(ShippedTreeMemo::Signatures)
Rigor::Cache::EngineSource.singleton_class.prepend(ShippedTreeMemo::EngineDigest)
