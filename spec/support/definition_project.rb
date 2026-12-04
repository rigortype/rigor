# frozen_string_literal: true

require "fileutils"
require "tmpdir"
require "rigor/protection/discovery_seed"
require "rigor/reflection/definition_answer"

# A small project on disk for the definition specs (#143 S3): its fold, the scope seeded from that fold, and the
# site reader over the fold's bundles. `sig` is the text of one signature file, for an environment that knows a
# module the source does not declare.
class DefinitionProject
  attr_reader :dir, :fold, :scope, :sites

  def initialize(files, sig: nil)
    files = { "a.rb" => files } if files.is_a?(String)
    @dir = File.realpath(Dir.mktmpdir("rigor-definition-project-"))
    paths = files.map { |name, source| path(name).tap { |file| File.write(file, source) } }
    bundles = Rigor::Protection::DiscoverySeed.bundles(paths: paths)
    @fold = Rigor::Protection::DiscoverySeed.fold_for_buffer(paths: paths, bundles: bundles, buffer: nil)
    base = Rigor::Scope.empty(environment: environment(sig))
    @scope = base.with_discovery(base.discovery.with(**fold.tables))
    @sites = Rigor::Reflection::DefinitionSites.for_fold(fold)
  end

  def path(name) = File.join(dir, name)

  def remove = FileUtils.rm_rf(dir)

  # `scope` as a constant read in `nesting` (innermost first) sees it: in the class body, or in an instance `def`
  # of the innermost class when `instance`.
  def scope_in(*nesting, instance: false)
    placed = scope.with_lexical_nesting(nesting)
    return placed if nesting.empty?

    combinator = Rigor::Type::Combinator
    owner = nesting.fetch(0)
    placed.with_self_type(instance ? combinator.nominal_of(owner) : combinator.singleton_of(owner))
  end

  # An answer as `["a.rb:line", ...]` (1-based) or its refusal reason.
  def lines(answer)
    return answer.reason if answer.refused?

    answer.sites.map do |site|
      "#{File.basename(site.path)}:#{File.binread(site.path).byteslice(0, site.selection.fetch(0)).count("\n") + 1}"
    end
  end

  private

  def environment(sig)
    return Rigor::Environment.default if sig.nil?

    FileUtils.mkdir_p(path("sig"))
    File.write(path("sig/project.rbs"), sig)
    Rigor::Environment.for_project(root: dir, signature_paths: [path("sig")])
  end
end
