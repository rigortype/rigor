# frozen_string_literal: true

# 135-M1 (#3557): the syntactic exposure pre-filter. Prints, for one target directory, every file that holds a local
# bound to a non-empty Array or Hash literal and later handed off: read bare as an argument of a call, `yield` or
# `super`, or as the receiver of a method neither Array nor Hash defines. The engine run (RIGOR_MUT_ARM=log) is then
# restricted to these files; it, not this scan, decides what a site is.
#
#   bundle exec ruby tool/mut_m1/scan.rb TARGET_DIR [CONFIG] > files.txt     (counts on stderr)
require "prism"
require "yaml"

target = ARGV.fetch(0)
config_name = ARGV[1] || %w[.rigor.yml .rigor.dist.yml].find { |name| File.exist?(File.join(target, name)) }
config = config_name ? YAML.safe_load_file(File.join(target, config_name)) || {} : {}
paths = Array(config["paths"] || ["."])
excludes = Array(config["exclude"])
CORE = (Array.instance_methods | Hash.instance_methods).to_set

# Visits one frame (a def body, or the program) and counts hand-offs of literal-bound locals.
class Frame < Prism::Visitor
  attr_reader :sites

  def initialize
    super
    @literal = {}
    @sites = 0
  end

  def visit_local_variable_write_node(node)
    super
    value = node.value
    if (value.is_a?(Prism::ArrayNode) && !value.elements.empty?) ||
       (value.is_a?(Prism::HashNode) && !value.elements.empty?)
      @literal[node.name] = true
    end
  end

  def visit_call_node(node)
    hand_off(node.arguments&.arguments, node.block)
    receiver = node.receiver
    @sites += 1 if receiver.is_a?(Prism::LocalVariableReadNode) && @literal[receiver.name] && !CORE.include?(node.name)
    super
  end

  def visit_yield_node(node)
    hand_off(node.arguments&.arguments, nil)
    super
  end

  def visit_super_node(node)
    hand_off(node.arguments&.arguments, node.block)
    super
  end

  def visit_def_node(node) = nil

  private

  def hand_off(arguments, block)
    reads = Array(arguments).flat_map do |arg|
      case arg
      when Prism::SplatNode then [arg.expression]
      when Prism::KeywordHashNode
        arg.elements.grep(Prism::AssocNode).map { |pair| pair.value.is_a?(Prism::ImplicitNode) ? pair.value.value : pair.value }
      else [arg]
      end
    end
    reads << block.expression if block.is_a?(Prism::BlockArgumentNode)
    @sites += reads.count { |read| read.is_a?(Prism::LocalVariableReadNode) && @literal[read.name] }
  end
end

# Runs a {Frame} over the program and over every def body.
class Defs < Prism::Visitor
  attr_reader :sites

  def initialize
    super
    @sites = 0
  end

  def visit_def_node(node)
    frame = Frame.new
    node.body&.accept(frame)
    @sites += frame.sites
    super
  end
end

files = paths.flat_map do |path|
  full = File.join(target, path)
  File.file?(full) ? [full] : Dir.glob(File.join(full, "**", "*.rb"))
end.uniq.sort
total = 0
kept = 0
files.each do |file|
  relative = file.delete_prefix("#{target}/").delete_prefix("./")
  next if excludes.any? { |pattern| File.fnmatch?(pattern, relative, File::FNM_PATHNAME | File::FNM_EXTGLOB) }
  next unless File.file?(file)

  result = Prism.parse_file(file)
  next unless result.success?

  top = Frame.new
  result.value.accept(top)
  defs = Defs.new
  result.value.accept(defs)
  sites = top.sites + defs.sites
  next if sites.zero?

  total += sites
  kept += 1
  puts relative
end
warn "#{target}: #{files.size} files, #{kept} candidate files, #{total} syntactic hand-offs"
