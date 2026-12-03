# frozen_string_literal: true

# 135-M1 (#3557), F-1 / O10: rows added and removed per target, and the coverage figures, base against the arm.
#   ruby tool/mut_m1/f1.rb tmp/f1
require "json"

root = ARGV.fetch(0)
read = ->(name) { JSON.parse(File.read(File.join(root, name), encoding: "UTF-8")) }
key = ->(d) { [d["path"], d["line"], d["column"], d["rule"], d["message"]] }
%w[lib-check redmine mastodon].each do |target|
  base = read.call("#{target}-base.json")
  arm = read.call("#{target}-proto.json")
  b = base["diagnostics"].map(&key)
  a = arm["diagnostics"].map(&key)
  files = [base, arm].map { |doc| doc.dig("stats", "target_files") }
  log = File.join(root, "#{target}-proto.log.jsonl")
  floors = File.exist?(log) ? File.readlines(log).count { |line| line.include?('"escapes":true') } : 0
  puts "#{target}: files #{files.inspect}, base rows #{b.size}, arm rows #{a.size}, removed #{(b - a).size}, " \
       "added #{(a - b).size}, escaping hand-offs logged #{floors}"
  (b - a).each { |d| puts "  - #{d.join(':')}" }
  (a - b).each { |d| puts "  + #{d.join(':')}" }
end
base = read.call("lib-coverage-base.json")
arm = read.call("lib-coverage-proto.json")
figures = lambda do |doc|
  s = doc.fetch("summary")
  shaped = doc.dig("by_tier", "shaped", "count")
  { expressions: s["expressions_typed"], precise: s["precise_count"], shaped: shaped, call_sites: s["call_sites"],
    dynamic_calls: s["dynamic_call_count"], precision: s["precise_count"].fdiv(s["expressions_typed"]),
    dynamic_call_share: s["dynamic_call_count"].fdiv(s["call_sites"]),
    shaped_share: shaped.fdiv(s["expressions_typed"]) }
end
fb = figures.call(base)
fa = figures.call(arm)
fb.each_key do |name|
  delta = fa[name] - fb[name]
  puts format("%-20s base %-22s arm %-22s delta %s", name, fb[name], fa[name], delta.is_a?(Float) ? format("%+.6f", delta) : format("%+d", delta))
end
puts "by_tier:"
base["by_tier"].each do |tier, row|
  other = arm["by_tier"][tier]["count"]
  puts format("  %-18s %8d -> %8d (%+d)", tier, row["count"], other, other - row["count"])
end
