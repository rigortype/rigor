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

    # The rows the block reads for `dir`, read once for a shipped directory.
    def signatures(dir, skip_hidden:, &)
      return yield unless shipped?(dir)

      (@signatures ||= {})[[dir.to_s, skip_hidden]] ||= yield
    end

    # The digest of this checkout's own source, which an example's stub of `EngineSource.root` never asks for.
    def engine_digest = @engine_digest ||= yield
  end

  # `RBS::EnvironmentLoader#each_signature` with each directory's files taken from the memo. The gem's own method
  # reads them, one directory at a time, so the rows are the ones the bundled rbs version makes.
  module Signatures
    def each_signature
      return super unless block_given? && ShippedTreeMemo.enabled?

      seen = Set.new
      each_dir.to_a.each do |source, dir|
        rows = ShippedTreeMemo.signatures(dir, skip_hidden: !source.is_a?(Pathname)) do
          read = []
          @shipped_tree_memo_dir = [source, dir]
          super { |_source, *row| read << row }
          read
        ensure
          @shipped_tree_memo_dir = nil
        end
        rows.each { |path, *parsed| yield source, path, *parsed if seen.add?(path) }
      end
    end

    def each_dir(&block)
      return enum_for(:each_dir) unless block
      return super unless @shipped_tree_memo_dir

      yield(*@shipped_tree_memo_dir)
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
