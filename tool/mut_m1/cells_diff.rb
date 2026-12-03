# frozen_string_literal: true

# 135-M1 (#3557), O14: the matrix cells two arms answer differently. usage: cells_diff.rb BASE.json ARM.json
require "json"

base, arm = ARGV.map { |path| JSON.parse(File.read(path)).to_h { |cell| [cell["id"], cell] } }
pinned_mismatch = base.values.reject { |c| c["pinned"].start_with?(c["kind"]) }
puts "rows: #{base.size}; base cells off their pin: #{pinned_mismatch.map { |c| c['id'] }.inspect}"
%w[kind].each do |key|
  tally = Hash.new(0)
  base.each_value { |c| tally[[c[key], arm.fetch(c["id"])[key]]] += 1 }
  puts "base -> arm (#{key}): #{tally.sort.map { |(b, a), n| "#{b}->#{a}: #{n}" }.join(', ')}"
end
puts
puts "| Row | Group | Record | Base | Arm | Base fires | Arm fires | Base dumps | Arm dumps |"
puts "|---|---|---|---|---|---|---|---|---|"
base.each_value do |b|
  a = arm.fetch(b["id"])
  next if b["kind"] == a["kind"] && b["fires"] == a["fires"] && b["dumps"] == a["dumps"]

  cols = [b["id"], b["group"], b["record"].to_s, b["pinned"], a["kind"], b["fires"].join(" "), a["fires"].join(" "),
          b["dumps"].join(" ; "), a["dumps"].join(" ; ")]
  puts "| #{cols.map { |c| c.to_s.gsub('|', '\\|') }.join(' | ')} |"
end
