# frozen_string_literal: true

require "spec_helper"
require_relative "../../tool/dispatch_answer_census"

# ADR-116 WD14 I9 (#3570): `Rigor::TypingState.slots` under the five ways Rigor is loaded, each in a fresh process:
# `require "rigor"`, a `rigor check` run, `rigor/inference/method_dispatcher/rbs_dispatch` alone, the language
# server, and `rigor/plugin` (what a plugin author requires). A slot is declared when its file is required, so a move
# that drops or adds a `require` changes which slots a load path declares.
#
# What holds on master, and so what this spec checks: the three paths that load the whole engine declare the same
# names, each once, and the two partial paths declare a subset of them. The ORDER differs between the whole-engine
# paths on master (a check run requires the resolution chain before the tier's lookup slots, `require "rigor"` after),
# so the order is compared per path between a base and a head engine instead, by
# `tool/dispatch_answer_census.rb --load-paths`, which a WD14 move slice runs as part of gate N.
module TypingStateLoadPaths
  ROOT = File.expand_path("../..", __dir__)
  CHECK_PROJECT = File.join(ROOT, DispatchAnswerCensus::FIXTURE)
  WHOLE_ENGINE = %w[rigor check language_server].freeze
  PARTIAL = %w[file plugin].freeze
end

RSpec.describe "ADR-116 WD14 I9: TypingState.slots under every load path" do
  # One fresh process per load path, for the whole group.
  def self.names
    @names ||= DispatchAnswerCensus::LOAD_PATHS.keys.to_h do |path|
      [path, DispatchAnswerCensus.slot_names(File.join(TypingStateLoadPaths::ROOT, "lib"), path,
                                             TypingStateLoadPaths::CHECK_PROJECT)]
    end
  end

  let(:names) { self.class.names }

  # Guard: `TypingState.declare` raises on a name declared twice, so no engine edit that still loads fails this.
  it "declares each slot once under every load path" do
    duplicated = names.transform_values { |list| list.tally.select { |_, count| count > 1 }.keys }.reject do |_, d|
      d.empty?
    end
    expect(duplicated).to be_empty
  end

  it "declares the same slots under every path that loads the whole engine" do
    reference = names.fetch("rigor").sort
    differing = TypingStateLoadPaths::WHOLE_ENGINE.filter_map do |path|
      list = names.fetch(path).sort
      "#{path}: missing #{reference - list}, extra #{list - reference}" unless list == reference
    end
    expect(differing).to be_empty, differing.join("\n")
  end

  # Guard: `require "rigor"` reaches every file the two partial paths load by more than one require, so no single
  # removed require fails this today (dropping `rigor/plugin` from `lib/rigor.rb` passes).
  it "declares under a partial load path only slots the whole engine declares" do
    whole = names.fetch("rigor")
    stray = TypingStateLoadPaths::PARTIAL.to_h { |path| [path, names.fetch(path) - whole] }.reject { |_, extra| extra.empty? }
    expect(stray).to be_empty
  end

  it "reads the tier's own slots under the file-alone path" do
    expect(names.fetch("file")).to include("mixin_ancestor_dispatch", "core_stdlib_ancestor_dispatch")
  end
end
