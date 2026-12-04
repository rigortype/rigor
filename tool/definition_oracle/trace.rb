# frozen_string_literal: true

# The definition oracle's trace hook (#143 S4, falsifier F-11): loaded with `-r` into the process that runs a
# project's tests. For every Ruby (`:call`) and C (`:c_call`) method entered from a frame in a file under
# `$DEFINITION_ORACLE_ROOT/app/` or `/lib/`, it records the caller's call node (the node id CRuby's compiler gave
# it) and the method entered: `path:line` of a Ruby method, or `C:<owner>` for a C one. At exit it writes one TSV
# row per distinct `(path, node id, line, callee name, method name, callee)` to `$DEFINITION_ORACLE_OUT`.
#
# Run the traced Ruby with no compile cache (bootsnap off): the node ids must come from a fresh compile.
# `tool/definition_oracle.rb` says how the rows are read.
require "set"

module DefinitionOracleTrace
  ROOT = File.realpath(ENV.fetch("DEFINITION_ORACLE_ROOT"))
  PREFIXES = [File.join(ROOT, "app/"), File.join(ROOT, "lib/")].freeze
  OUT = ENV.fetch("DEFINITION_ORACLE_OUT")
  SEEN = Set.new

  # The caller's frame: for a Ruby method the frame below the method's own, for a C method (which has none) the
  # frame below this hook's.
  def self.caller_of(trace)
    location = trace.event == :call ? caller_locations(3, 1)&.first : caller_locations(2, 1)&.first
    return nil if location.nil?

    path = location.absolute_path || location.path
    return nil unless path && PREFIXES.any? { |prefix| path.start_with?(prefix) }

    [path, location]
  end

  def self.node_id(location)
    RubyVM::AbstractSyntaxTree.node_id_for_backtrace_location(location)
  rescue StandardError
    nil
  end

  TRACE = TracePoint.new(:call, :c_call) do |trace|
    path, location = caller_of(trace)
    next if path.nil?

    id = node_id(location)
    next if id.nil?

    callee = trace.event == :call ? "#{trace.path}:#{trace.lineno}" : "C:#{trace.defined_class}"
    SEEN << [path, id, location.lineno, trace.callee_id, trace.method_id, callee].freeze
  end

  at_exit do
    TRACE.disable
    File.open(OUT, "w") { |io| SEEN.each { |row| io.puts(row.join("\t")) } }
  end
end

DefinitionOracleTrace::TRACE.enable
