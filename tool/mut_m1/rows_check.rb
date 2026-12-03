# frozen_string_literal: true

# 135-M1 (#3557): the gate "no detection lost at a hand-off a row calls a borrow".
#   ruby tool/mut_m1/rows_check.rb tmp/m1 tool/mut_m1/stdlib_rows.txt
# A seed is behind borrows only when every hand-off of its statement is a core-class reader's argument (`core_row`)
# or names a callee in the rows file. For those, the +rows arm must detect whatever base detects.
require "json"

root, rows_file = ARGV
rows = File.readlines(rows_file, chomp: true).to_set
hit = lambda do |file, seed|
  next nil unless File.size?(file)

  JSON.parse(File.read(file, encoding: "UTF-8"))["diagnostics"].any? do |d|
    d["severity"] != "info" && d["path"] == seed["path"] && d["line"] == seed["line"]
  end
end
per_callee = Hash.new { |hash, key| hash[key] = Hash.new(0) }
total = Hash.new(0)
lost = []
Dir.glob(File.join(root, "*", "seeds.json")).each do |file|
  dir = File.dirname(file)
  next if File.basename(dir) == "probe"

  docs = %w[base proto rows].to_h do |arm|
    path = File.join(dir, "#{arm}.json")
    [arm, File.size?(path) ? JSON.parse(File.read(path, encoding: "UTF-8"))["diagnostics"] : nil]
  end
  at = docs.transform_values do |diagnostics|
    diagnostics&.reject { |d| d["severity"] == "info" }&.to_set { |d| [d["path"], d["line"]] }
  end
  JSON.parse(File.read(file))["seeds"].each do |seed|
    events = seed["events"]
    kinds = events.map { |e| e["kind"] == "core_row" ? :core_row : (rows.include?(e["callee"]) ? :stdlib_row : :other) }
    next if kinds.include?(:other)

    key = [seed["path"], seed["line"]]
    next unless at["base"]&.include?(key)

    label = kinds.include?(:stdlib_row) ? "stdlib row" : "core reader row"
    total["#{label}: base detects"] += 1
    total["#{label}: prototype detects"] += 1 if at["proto"].include?(key)
    total["#{label}: +rows detects"] += 1 if at["rows"].include?(key)
    lost << "#{File.basename(dir)} #{seed['path']}:#{seed['line']}" unless at["rows"].include?(key)
    events.map { |e| e["callee"] }.uniq.each do |callee|
      per_callee[callee][:base] += 1
      per_callee[callee][:proto] += 1 if at["proto"].include?(key)
      per_callee[callee][:rows] += 1 if at["rows"].include?(key)
    end
  end
end
total.sort.each { |label, count| puts "#{label}: #{count}" }
puts "lost behind a row in the +rows arm: #{lost.size} #{lost.inspect}"
puts "| callee | base detects | prototype detects | +rows detects |\n|---|---|---|---|"
per_callee.sort_by { |callee, counts| [-counts[:base], callee] }.each do |callee, counts|
  puts "| `#{callee}` | #{counts[:base]} | #{counts[:proto]} | #{counts[:rows]} |"
end
