# frozen_string_literal: true

require "prism"
require "tmpdir"
require "rigor/analysis/reachability/scan"
require "rigor/effects/collector"
require "rigor/reflection/local_binding"
require "rigor/references/shape_walk"
require "rigor/sig_gen"
require_relative "../../reflective_spelling_matrix"
require_relative "../../spec_tmpdir"

# Spelling-matrix columns for the check rules, reachability, effects, sig-gen, Lens/LSP and local-binding sites.
module ReflectiveSpellingMatrix
  # The entry points these columns drive that cost a build: one per process, shared by every cell.
  module AnalysisColumns
    module_function

    def index(source)
      root = Prism.parse(source).value
      [root, Rigor::Inference::ScopeIndexer.index(root, default_scope: Rigor::Scope.empty)]
    end

    # A sig-gen run over `source` as the only project file, with a constructor observation of `0` for `Box`.
    def sig_gen(source)
      @sig_gen_dir ||= SpecTmpdir.suite_lifetime("rigor-matrix-sig-gen")
      @sig_gen_configuration ||= Rigor::Configuration.new(
        Rigor::Configuration::DEFAULTS.merge("paths" => [@sig_gen_dir])
      )
      @sig_gen_environment ||= Rigor::ProjectEnvironment.build(configuration: @sig_gen_configuration, source_files: [])
      path = File.join(@sig_gen_dir, "box.rb")
      File.write(path, source)
      observations = { ["Box", :initialize] => [[Rigor::Type::Combinator.constant_of(0)]] }
      Rigor::SigGen::Generator.new(configuration: @sig_gen_configuration, paths: [path], observations: observations,
                                   environment: @sig_gen_environment).run
    end

    # The parameter-name inlay hints of `source`, as labels in source order.
    def parameter_name_hints(source)
      require "rigor/language_server"
      @buffer_table ||= Rigor::LanguageServer::BufferTable.new
      configuration = Rigor::Configuration.new("paths" => [])
      @inlay_context ||= Rigor::LanguageServer::ProjectContext.new(configuration: configuration)
      @inlay_provider ||= Rigor::LanguageServer::InlayHintProvider.new(buffer_table: @buffer_table,
                                                                       project_context: @inlay_context)
      @parameter_names ||= Rigor::LanguageServer::EditorSettings.new(inlay_hints: { "parameterNames" => true })
      uri = "file:///tmp/rigor-matrix-inlay.rb"
      @buffer_table.open(uri: uri, bytes: source, version: 1)
      whole = { start: { line: 0, character: 0 }, end: { line: 1000, character: 0 } }
      @inlay_provider.provide(uri: uri, range: whole, settings: @parameter_names).map { |hint| hint[:label] }
    end
  end

  # The name the rule reads off a block call: its own, or the literal a `send` names.
  column "rigor/analysis/check_rules/rebinding_block_callees.rb#SEND_CALLS",
         target: :module_eval, program: "%<prelude>s%<call>s { }\n" do |_source, node|
    Rigor::Analysis::CheckRules::RebindingBlockCallees.send_target(node)
  end

  # `[name, receiver]` of the method a block call reaches, the handle chains (`method(:m).call`) included.
  column "rigor/analysis/check_rules/rebinding_block_callees/dispatch.rb#METHOD_READERS",
         target: :module_eval, program: "%<prelude>s%<call>s { }\n" do |_source, node|
    name, receiver = Rigor::Analysis::CheckRules::RebindingBlockCallees::Dispatch.dispatch(node)
    [name, receiver.is_a?(Prism::Node) ? receiver.slice : receiver]
  end

  # How many `return`s in the `ensure` the rule reports: 0 when the call's block is a frame barrier.
  column "rigor/analysis/check_rules/return_in_ensure_collector.rb#REFLECTIVE_SEND_CALL_NAMES",
         target: :define_method, args: ":m",
         program: "class K\n%<prelude>s  def run\n    begin\n    ensure\n      " \
                  "%<call>s do\n        return 1\n      end\n    end\n  end\nend\n" do |source, _node|
    Rigor::Analysis::CheckRules::ReturnInEnsureCollector.new(nil).collect(Prism.parse(source).value).size
  end

  # How many `return`s in the `ensure` the rule reports for a lambda spelling: 0 when the
  # call's block is a frame barrier (`lambda` reaches the private `Kernel#lambda` by the
  # direct, `self`/`Kernel`, and any-receiver `send` spellings alike).
  column "rigor/analysis/check_rules/return_in_ensure_collector.rb#LAMBDA_SEND_CALL_NAMES",
         target: :lambda, args: "",
         program: "class K\n%<prelude>s  def run\n    begin\n    ensure\n      " \
                  "%<call>s do\n        return 1\n      end\n    end\n  end\nend\n" do |source, _node|
    Rigor::Analysis::CheckRules::ReturnInEnsureCollector.new(nil).collect(Prism.parse(source).value).size
  end

  # The `call.deprecated-ruby2-keywords` messages under a stated 4.1 runtime.
  column "rigor/analysis/check_rules/ruby_deprecations.rb#SEND_NAMES",
         target: :ruby2_keywords, args: ":m",
         program: "class K\n%<prelude>s  o = Object.new\n  %<call>s\nend\n" do |source, _node|
    root, index = AnalysisColumns.index(source)
    Rigor::Analysis::CheckRules::RubyDeprecations.diagnostics("matrix.rb", root, index, "4.1").map(&:message).sort
  end

  # The ancestry edges and declared includes the reachability scan records for a mixin call in `C`'s body.
  column "rigor/analysis/reachability/send_spellings.rb#SENDS",
         target: :include, args: "M",
         program: "module M; end\nclass K; end\n" \
                  "class C\n%<prelude>s  o = Object.new\n  %<call>s\nend\n" do |source, _node|
    result = Rigor::Analysis::Reachability::Scan.call(path: "lib/matrix.rb", source: source)
    ancestries = result.ancestries.map { |row| "#{row.target&.as_written} < #{row.ancestor&.as_written}" }
    includes = result.declarations.flat_map { |decl| Array(decl.includes).map { |inc| "#{decl.fqn} < #{inc}" } }
    (ancestries + includes).sort
  end

  # `K#run`'s effect edges and taint causes from a typed collection of the file.
  column "rigor/effects/unit_scan.rb#REFLECTIVE_SEND",
         target: :ping,
         program: "class K\n%<prelude>s  def self.ping(*) = nil\n  def ping(*) = nil\n  " \
                  "def run(name, names, prefix, items)\n    o = K.new\n    %<call>s\n  end\nend\n" \
                  "module Mod\n  def ping(*) = nil\nend\n" do |source, _node|
    root = Prism.parse(source).value
    collection = Rigor::Effects::Collector.collect_for("matrix.rb") do
      Rigor::Effects::Collector.record_root(root)
      Rigor::Inference::ScopeIndexer.index(root, default_scope: Rigor::Scope.empty(source_path: "matrix.rb"))
    end
    edges = Array(collection.edges["K#run"]).map do |edge|
      # A selector with invalid bytes (`send("\xff")`) is recorded as written; dumped so the answer serialises.
      selector = edge.selector.valid_encoding? ? edge.selector : edge.selector.dump
      "#{edge.receiver_class}#{edge.kind == :singleton ? '.' : '#'}#{selector}#{' (self)' if edge.self_call}"
    end
    causes = collection.summaries.fetch("K#run").causes.map { |cause, detail| detail ? "#{cause}(#{detail})" : cause }
    { "edges" => edges.sort, "causes" => causes.sort }
  end

  # Whether the scope's locals may be read by a name no occurrence spells: `LocalBinding::ReflectiveSpelling.of`,
  # read through `LocalBinding#reflective?`.
  column "rigor/reflection/local_binding/reflective_spelling.rb#of",
         target: :local_variable_get, args: ":x",
         program: "%<prelude>sdef run(o, name, names, prefix, items)\n  x = 1\n  %<call>s\nend\n" do |source, _node|
    Rigor::Reflection::LocalBinding.index(Prism.parse(source).value).find { |binding| binding.name == :x }.reflective?
  end

  # Whether the occurrence scan reads a string argument as code a string evaluator compiles: the shapes of the
  # ledger's claims on the word `label` (`ShapeWalk::Tables.code_consumer?`, read through `ShapeWalk#claims`).
  column "rigor/references/shape_walk/tables.rb#code_consumer?",
         target: :instance_eval, args: "\"label\"",
         program: "%<prelude>sdef run(o, name, names, prefix, items)\n  %<call>s\nend\n" do |source, _node|
    walk = Rigor::References::ShapeWalk.new(source, name: :label, stem: "label")
    walk.claims.map { |claim| claim.shape.to_s }.sort
  end

  # What sig-gen writes for the reader of an ivar a writer the call may declare can store anything into.
  column "rigor/sig_gen/generator.rb#SEND_NAMES",
         target: :attr_writer, args: ":count",
         program: "class Box\n  def initialize(count)\n    @count = count\n  end\n  attr_reader :count\n" \
                  "%<prelude>s  %<call>s\nend\n" do |source, _node|
    reader = AnalysisColumns.sig_gen(source).find { |candidate| candidate.method_name == :count }
    [reader&.rbs, reader&.skip_reason]
  end

  # The parameter-name inlay hints shown for the call's arguments.
  column "rigor/language_server/inlay_hint_provider.rb#FORWARDING_CALLS",
         target: :center, args: "10, '*'",
         program: "K = 'abc'\no = 'abc'\n%<prelude>s%<call>s\n" do |source, _node|
    AnalysisColumns.parameter_name_hints(source)
  end
end
