# frozen_string_literal: true

# 135-M1 (#3557), F15: seeds bugs after the hand-offs an engine run logged (RIGOR_MUT_ARM=log, RIGOR_MUT_LOG).
#
#   bundle exec ruby tool/mut_m1/inject.rb TARGET_COPY SITES.jsonl SEEDS.json
#
# A site is one (file, enclosing statement, local) with every hand-off the log holds for it. After the statement it
# writes, at the statement's indentation and each ending in `# mut-m1:<id>`:
#
#   tuple        LOCAL.first.zz_mut_seed                 a method no element class answers
#   hash shape   LOCAL[KEY].zz_mut_seed                  the same, on the first key's value
#                LOCAL[KEY_zz_typo].to_str               a typo'd key
#
# Only a local whose type at the hand-off is one tuple with an element or one hash shape with a Symbol or String
# first key is seeded. A site is skipped when the statement cannot take a following line (it leaves the frame, holds
# a heredoc, or sits on a line with other code) or when the seeded file no longer parses. TARGET_COPY is rewritten in
# place: it must be a private copy.
require "json"
require "prism"

target, sites_path, seeds_path = ARGV
LEAVES = [Prism::ReturnNode, Prism::BreakNode, Prism::NextNode, Prism::RedoNode, Prism::RetryNode].freeze
LEAVING_CALLS = %i[raise fail exit exit! abort throw].freeze
CLOSURES = [Prism::BlockNode, Prism::LambdaNode].freeze
FRAMES = [Prism::DefNode, Prism::ClassNode, Prism::ModuleNode, Prism::SingletonClassNode, Prism::ProgramNode].freeze

def path_to(node, offset, trail = [])
  trail << node
  child = node.compact_child_nodes.find do |c|
    c.location.start_offset <= offset && offset < c.location.end_offset
  end
  child ? path_to(child, offset, trail) : trail
end

def leaves?(node)
  return true if LEAVES.any? { |klass| node.is_a?(klass) }
  return true if node.is_a?(Prism::CallNode) && node.receiver.nil? && LEAVING_CALLS.include?(node.name)
  return false if FRAMES.any? { |klass| node.is_a?(klass) } || CLOSURES.any? { |klass| node.is_a?(klass) }

  node.compact_child_nodes.any? { |child| leaves?(child) }
end

def aligned?(source, lines, node)
  location = node.location
  head = lines[location.start_line - 1][0, location.start_column]
  tail = source.byteslice(location.end_offset..).to_s[/\A[^\n]*/]
  head.strip.empty? && tail.match?(/\A\s*(#.*)?\z/)
end

# The statement to seed after: the innermost statement holding `offset` that owns its lines, reached without leaving
# the frame and without leaving a closure that declares `local`.
def statement_for(source, lines, trail, local)
  (trail.size - 1).downto(1) do |index|
    node = trail[index]
    return nil if FRAMES.any? { |klass| node.is_a?(klass) }
    return nil if CLOSURES.any? { |klass| node.is_a?(klass) } && node.locals.include?(local.to_sym)
    next unless trail[index - 1].is_a?(Prism::StatementsNode)
    next unless aligned?(source, lines, node)
    # A statement that is the body of a modifier or a one-line block is not followed by a line of its own.
    return node
  end
  nil
end

def later_read?(trail, local, after)
  frame = trail.reverse.find { |node| FRAMES.any? { |klass| node.is_a?(klass) } }
  found = false
  walk = lambda do |node|
    next if found

    found = true if node.is_a?(Prism::LocalVariableReadNode) && node.name == local.to_sym &&
                    node.location.start_offset >= after
    node.compact_child_nodes.each { |child| walk.call(child) unless child.is_a?(Prism::DefNode) }
  end
  walk.call(frame)
  found
end

def seeds_for(local, shape)
  case shape["carrier"]
  when "tuple"
    shape["size"].to_i.positive? ? [["element", "#{local}.first.zz_mut_seed"]] : []
  when "hash_shape"
    key = shape["keys"]&.first
    return [] unless key&.match?(/\A(:[A-Za-z_]\w*|"[\w .-]*")\z/)

    typo = key.start_with?(":") ? "#{key}_zz_typo" : "#{key[0..-2]}_zz_typo\""
    [["element", "#{local}[#{key}].zz_mut_seed"], ["typo_key", "#{local}[#{typo}].to_str"]]
  else []
  end
end

events = File.readlines(sites_path, chomp: true).map { |line| JSON.parse(line) }.reject { |event| event["path"].nil? }
seeds = []
skipped = Hash.new(0)
next_id = 0
events.group_by { |event| event["path"] }.each do |path, in_file|
  file = File.join(target, path)
  source = File.binread(file).force_encoding("UTF-8")
  result = Prism.parse(source)
  unless result.success?
    skipped["unparsed file"] += in_file.size
    next
  end
  lines = source.lines
  sites = {}
  in_file.each do |event|
    plan = seeds_for(event["local"], event["shape"])
    if plan.empty?
      skipped["shape #{event['shape']['carrier']}"] += 1
      next
    end
    trail = path_to(result.value, event["offset"])
    statement = statement_for(source, lines, trail, event["local"])
    if statement.nil?
      skipped["no statement of its own"] += 1
      next
    end
    if leaves?(statement) || statement.slice.match?(/<<[~-]?["'`A-Z_]/)
      skipped["leaves the frame or holds a heredoc"] += 1
      next
    end
    key = [statement.location.end_line, event["local"]]
    site = sites[key] ||= {
      end_line: statement.location.end_line, indent: " " * statement.location.start_column, local: event["local"],
      plan: plan, events: [], later_read: later_read?(trail, event["local"], statement.location.end_offset),
      shape: event["shape"]["carrier"]
    }
    site[:events] << event.slice("kind", "callee", "escapes", "row", "frozen", "line")
  end
  # Bottom-up, so earlier line numbers hold; each insertion is kept only if the file still parses.
  sites.values.sort_by { |site| -site[:end_line] }.each do |site|
    added = site[:plan].map do |seed, text|
      next_id += 1
      [next_id, seed, "#{site[:indent]}#{text} # mut-m1:#{next_id}\n"]
    end
    trial = lines.dup
    trial[site[:end_line] - 1] = "#{trial[site[:end_line] - 1].chomp}\n"
    trial.insert(site[:end_line], *added.map(&:last))
    unless Prism.parse(trial.join).success?
      skipped["seeded file does not parse"] += 1
      next
    end
    lines = trial
    added.each do |id, seed, _|
      seeds << { id: id, path: path, seed: seed, local: site[:local], shape: site[:shape],
                 later_read: site[:later_read], events: site[:events] }
    end
  end
  File.write(file, lines.join)
  final = File.readlines(file)
  by_id = {}
  final.each_with_index { |text, index| (id = text[/# mut-m1:(\d+)$/, 1]) && (by_id[id.to_i] = index + 1) }
  seeds.each { |seed| seed[:line] ||= by_id[seed[:id]] if seed[:path] == path }
end
File.write(seeds_path, JSON.pretty_generate(seeds: seeds, skipped: skipped, events: events.size))
warn "#{target}: #{events.size} hand-offs, #{seeds.size} seeds at #{seeds.map { |s| [s[:path], s[:line]] }.size} lines; skipped #{skipped}"
