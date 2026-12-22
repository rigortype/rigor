# frozen_string_literal: true

require "spec_helper"
require "prism"

# Self-check gate for issue #4123: a Prism parse in product code with no `version:` reads another Ruby than the
# configured `target_ruby`, and which one depends on the Prism line. Project source is parsed through
# `Rigor::Source::ProjectParse`, or with `version:` at a call that holds the configuration.
#
# It reads the call as written: a `Prism.parse*` / `Prism.lex*` call on the constant itself, whose own arguments must
# spell `version:`. A `**options` splat does not count, because it can be empty, and neither does a literal
# `version: nil`, which is Prism's default. `Ripper` and `Prism::Translation` read the running Ruby or one fixed
# version, so any mention of either counts. A receiver held in a variable, a `send` and an alias are not seen.
RSpec.describe "a Prism parse in product code names its Ruby version" do
  # The versionless calls that read no project source, by file, with the reason. Prefer converting a call.
  let(:allowed) do
    {
      "lib/rigor/type/refined.rb" => [1, "checks one numeric literal, whose grammar no Ruby version changed"],
      "plugins/rigor-sorbet/lib/rigor/plugin/sorbet.rb" => [1, "a `::Name` constant path built from a name"]
    }
  end

  let(:root) { File.expand_path("../..", __dir__) }
  let(:sources) do
    Dir.glob("{lib,plugins/*/lib}/**/*.rb", base: root).to_h { |path| [path, File.read(File.join(root, path))] }
  end

  # The source's direct parses, `[versionless, versioned]`.
  def parse_calls(source)
    nodes = Rigor::Source::NodeWalker.each(Prism.parse(source).value).to_a
    calls = nodes.grep(Prism::CallNode).select { |call| parse_call?(call) }
    versionless, versioned = calls.partition { |call| !versioned?(call) }
    [versionless + nodes.select { |node| other_parser?(node) }, versioned]
  end

  # A `ProjectParse` call needs no `version:`, but a literal nil one switches the target off.
  def parse_call?(call)
    return false unless call.name.match?(/\A(?:parse|lex|dump|profile)(?:_\w+)?\??\z/)

    receiver = call.receiver&.slice.to_s.delete("() ").delete_prefix("::")
    receiver == "Prism" || (receiver.end_with?("ProjectParse") && nil_version?(call))
  end

  def other_parser?(node)
    (node.is_a?(Prism::ConstantReadNode) || node.is_a?(Prism::ConstantPathNode)) &&
      ["Ripper", "Prism::Translation"].include?(node.slice.delete_prefix("::"))
  end

  def version(call)
    keywords = call.arguments&.arguments&.last
    return unless keywords.is_a?(Prism::KeywordHashNode)

    keywords.elements.grep(Prism::AssocNode).find { |element| element.key.slice == "version:" }&.value
  end

  def nil_version?(call) = version(call).is_a?(Prism::NilNode)

  def versioned?(call) = !version(call).nil? && !nil_version?(call)

  it "passes `version:` everywhere but the listed calls" do
    found = sources.transform_values { |source| parse_calls(source).first }.reject { |_path, calls| calls.empty? }
    lines = found.flat_map { |path, calls| calls.map { "#{path}:#{it.location.start_line}" } }
    expect(found.transform_values(&:size)).to eq(allowed.transform_values(&:first)), lines.join("\n")
  end

  it "reads the engine's and the plugins' parses" do
    expect(sources.sum { |_path, source| parse_calls(source).last.size }).to be >= 30
    shared = sources.select { |_path, source| source.include?("ProjectParse.parse") }.keys
    expect([shared.grep(/\Alib/).size, shared.grep(/\Aplugins/).size]).to all(be >= 15)
  end

  it "tells a versioned call from the shapes that carry no version" do
    count = ->(source) { parse_calls(source).map(&:size) }
    expect(count.call("Prism.parse(x, filepath: y, version: v)")).to eq([0, 1])
    ["Prism.parse(x)", "Prism.parse(x, filepath: y)", "Prism.parse(x, **options)", "::Prism.parse_file(x)",
     "Prism.parse_lex(x)", "Prism.lex(x)", "Prism.parse_success?(x)", "Prism::parse(x)", "(Prism).parse(x)",
     "Prism.parse(x, version: nil)", "Source::ProjectParse.parse(x, version: nil)", "Ripper.sexp(x)", "::Ripper.new(x)",
     "Prism::Translation::Parser.parse(x)", "class Tree < Prism::Translation::Ripper\nend"].each do |source|
      expect(count.call(source)).to eq([1, 0]), source
    end
    expect(count.call("Other.parse(x)\nPrism::Visitor.new\nSource::ProjectParse.parse(x)\n")).to eq([0, 0])
  end
end
