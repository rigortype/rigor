# frozen_string_literal: true

# 135-M1 (#3557), F15: detections per arm from tmp/m1/*/{seeds,base,proto,rows}.json.
#
#   ruby tool/mut_m1/tally.rb tmp/m1 [--callees] [--lost] [--targets]
#
# A seed is detected when the arm reports any non-info diagnostic on its line. A site's class:
#   rowless   some hand-off of the statement escapes under the prototype (nothing answers the call, only a signature
#             does, a container keeps the argument, a `yield`, a `super`, frame access, a rowless receiver use);
#   resolved  every hand-off resolves to project definitions (today's callee census owns them);
#   borrow    every hand-off is an argument of a core-class reader (a row calls it a borrow), or mixes that with
#             resolved ones.
require "json"

root = ARGV.fetch(0)
ARMS = %w[base proto rows].freeze

def site_class(seed)
  kinds = seed["events"].map { |event| event["kind"] }
  return "rowless" if seed["events"].any? { |event| event["escapes"] }
  return "resolved" if kinds.all?("resolved")

  "borrow"
end

def lines_reported(path)
  return nil unless File.size?(path)

  JSON.parse(File.read(path, encoding: "UTF-8")).fetch("diagnostics").reject { |d| d["severity"] == "info" }
      .group_by { |d| [d["path"], d["line"]] }
end

seeds = []
others = Hash.new { |hash, key| hash[key] = {} }
Dir.glob(File.join(root, "*", "seeds.json")).each do |file|
  target = File.basename(File.dirname(file))
  next if target == "probe"

  data = JSON.parse(File.read(file))
  reports = ARMS.to_h { |arm| [arm, lines_reported(File.join(File.dirname(file), "#{arm}.json"))] }
  seed_lines = data["seeds"].to_set { |seed| [seed["path"], seed["line"]] }
  reports.each do |arm, report|
    next if report.nil?

    others[target][arm] = report.reject { |key, _| seed_lines.include?(key) }.values.flatten
                                .map { |d| [d["path"], d["line"], d["column"], d["rule"], d["message"]] }
  end
  data["seeds"].each do |seed|
    hits = reports.transform_values { |report| report && report.fetch([seed["path"], seed["line"]], []) }
    seeds << seed.merge("target" => target, "class" => site_class(seed),
                        "hit" => hits.transform_values { |h| h.nil? ? nil : !h.empty? },
                        "rules" => hits.transform_values { |h| Array(h).map { |d| d["rule"] }.uniq })
  end
end

def row(label, group)
  base = group.select { |seed| seed["hit"]["base"] }
  cells = [label, group.size, base.size]
  %w[proto rows].each do |arm|
    ran = base.reject { |seed| seed["hit"][arm].nil? }
    cells << "#{ran.count { |seed| seed['hit'][arm] }}/#{ran.size}"
    cells << ran.count { |seed| !seed["hit"][arm] }
  end
  gained = group.reject { |seed| seed["hit"]["base"] }
  cells << %w[proto rows].map { |arm| gained.count { |seed| seed["hit"][arm] } }.join("/")
  "| #{cells.join(' | ')} |"
end

HEAD = "| %s | seeds | base detects | prototype detects | prototype loses | +rows detects | +rows loses | " \
       "gained (proto/+rows) |\n|---|---|---|---|---|---|---|---|"
puts format(HEAD, "class × seed")
%w[rowless resolved borrow].each do |klass|
  %w[element typo_key].each do |kind|
    puts row("#{klass}, #{kind}", seeds.select { |s| s["class"] == klass && s["seed"] == kind })
  end
  puts row("**#{klass}**", seeds.select { |s| s["class"] == klass })
end
puts row("**all**", seeds)
puts
puts "with a later read of the local in the frame (the exposure scan's population):"
puts format(HEAD, "class")
%w[rowless resolved borrow].each do |klass|
  puts row(klass, seeds.select { |s| s["class"] == klass && s["later_read"] })
end

if ARGV.include?("--targets")
  puts
  puts format(HEAD, "target, class")
  seeds.group_by { |s| [s["target"], s["class"]] }.sort.each { |(target, klass), group| puts row("#{target}, #{klass}", group) }
end

if ARGV.include?("--callees")
  puts
  puts format(HEAD, "kind, callee")
  expanded = seeds.flat_map do |seed|
    events = seed["events"].select { |event| seed["class"] != "rowless" || event["escapes"] }
    events.map { |event| [event["kind"], event["callee"]] }.uniq.map { |key| [key, seed] }
  end
  expanded.group_by(&:first).sort_by { |key, pairs| [-pairs.count { |_, s| s["hit"]["base"] }, key] }.each do |key, pairs|
    puts row(key.join(", "), pairs.map(&:last))
  end
end

if ARGV.include?("--lost")
  puts
  seeds.select { |s| s["hit"]["base"] && s["hit"]["proto"] == false }.each do |s|
    callees = s["events"].map { |e| "#{e['kind']}:#{e['callee']}" }.uniq.join(",")
    puts "#{s['target']} #{s['path']}:#{s['line']} #{s['seed']} #{s['local']} #{s['class']} #{callees} rows=#{s['hit']['rows'].inspect}"
  end
end

puts
puts "diagnostics off the seeded lines, over the seeded files:"
others.sort.each do |target, arms|
  next unless arms["base"] && arms["proto"]

  removed = arms["base"] - arms["proto"]
  added = arms["proto"] - arms["base"]
  next if removed.empty? && added.empty?

  puts "#{target}: base #{arms['base'].size}, removed #{removed.size}, added #{added.size}"
  removed.each { |d| puts "  - #{d.join(':')}" }
  added.each { |d| puts "  + #{d.join(':')}" }
end
