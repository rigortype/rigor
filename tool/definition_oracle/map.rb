# frozen_string_literal: true

# The definition oracle's node mapper (#143 S4, falsifier F-11): run with the Ruby the trace ran under, outside any
# bundle, so `prism` is the parser that Ruby compiled the traced files with and the node ids agree.
#
#   ruby tool/definition_oracle/map.rb TRACE.tsv SITES.jsonl
#
# It finds each traced call node by id and writes one JSON line per call site: its path, node id, name, the byte
# offset of its name, its line, its receiver (`nil`, `"self"` or `"other"`), whether it is `&.`, and the callees the
# trace recorded for it whose name is the call's, `method_missing`, or `initialize` for `new` (`[name, callee]`).
require "json"
require "prism"

module DefinitionOracleMap
  module_function

  def run(trace, out)
    rows = Hash.new { |hash, key| hash[key] = [] }
    File.foreach(trace) do |line|
      path, node_id, _line, callee_id, _method_id, callee = line.chomp.split("\t")
      rows[[path, Integer(node_id)]] << [callee_id, callee]
    end
    parsed = {}
    written = 0
    File.open(out, "w") do |io|
      rows.each do |(path, node_id), callees|
        site = site(path, node_id, callees, parsed)
        next if site.nil?

        io.puts(JSON.generate(site))
        written += 1
      end
    end
    warn "#{written} call sites"
  end

  def site(path, node_id, callees, parsed)
    return nil unless path.end_with?(".rb")

    node = (parsed[path] ||= nodes_by_id(path))[node_id]
    return nil unless node.is_a?(Prism::CallNode) && node.message_loc

    name = node.name.to_s
    kept = callees.select { |id, _| [name, "method_missing"].include?(id) || (name == "new" && id == "initialize") }
    return nil if kept.empty?

    { path: path, node_id: node_id, name: name, offset: node.message_loc.start_offset,
      line: node.location.start_line, receiver: receiver_kind(node), safe: node.safe_navigation?,
      callees: kept.uniq }
  end

  def receiver_kind(node)
    return nil if node.receiver.nil?

    node.receiver.is_a?(Prism::SelfNode) ? "self" : "other"
  end

  def nodes_by_id(path)
    table = {}
    stack = [Prism.parse_file(path).value]
    until stack.empty?
      node = stack.pop
      table[node.node_id] = node
      stack.concat(node.compact_child_nodes)
    end
    table
  end
end

DefinitionOracleMap.run(*ARGV.first(2)) if $PROGRAM_NAME == __FILE__
