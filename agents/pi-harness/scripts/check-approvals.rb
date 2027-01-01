#!/usr/bin/env ruby
# frozen_string_literal: true

# Whether the Pi harness's co-primary reviewers approved one head of a pull request, read from the review
# records the orchestrator posts as PR comments (contracts/README.md § "Review record").
#   check-approvals.rb PR SHA     SHA is the full head to land
#
# It passes only when, on SHA itself,
#   * xai/grok-4.6 and a Muse reviewer (acp/muse-wonder or acp/muse-spark) each have an approving record: no
#     severe finding, `Severe remaining: no` and `Verdict: Approved`;
#   * no record disagrees. A later approval of the same head does not clear a `Needs fix` on it: an unchanged
#     head is not reviewed again for a cleaner answer (docs/agents/contribution-flow.md § "Landing a pull
#     request" step 3);
#   * every other reviewer that has a record on the PR (Opus, Fable) has one on SHA too. The one exception is
#     Muse Spark, which a Muse Wonder record on SHA replaces: Wonder is the stronger tier of the same pass.
# A report comment it cannot read refuses the landing, since it may hold a `Needs fix`.
#
# Only comments by an owner, member or collaborator count: anyone can comment on a public repository. The
# records are as honest as whoever posted them: this proves neither which model wrote a report nor that the
# reviewer's tier fits the PR.
#
# Exit status: 0 approved, 1 not approved or unreadable, 2 usage error.

require "json"
require "open3"

GROK = "xai/grok-4.6"
WONDER = "acp/muse-wonder"
SPARK = "acp/muse-spark"
TRUSTED = %w[OWNER MEMBER COLLABORATOR].freeze
# The rule bin/land-pr counts reports by: such a line among the comment's first six.
HEADING = /\A[#* ]*Review report [0-9]{1,2}(?:[^0-9]|\z)/
FIELDS = {
  "reviewer" => %r{\AReviewer: ([\w.-]+/[\w.-]+)\z},
  "severe" => /\ASevere (\d+) \| Moderate \d+ \| Minor \d+ \| Nit \d+\z/,
  "remaining" => /\ASevere remaining: (yes|no)\z/,
  "verdict" => /\AVerdict: (Approved|Needs fix)\z/
}.freeze

def refuse(reasons)
  warn "check-approvals: not approved:"
  reasons.each { |reason| warn "  #{reason}" }
  exit 1
end

def fetch_comments(number)
  out, err, status = Open3.capture3("gh", "api", "--paginate", "--slurp",
                                    "repos/rigortype/rigor/issues/#{number}/comments?per_page=100")
  refuse(["cannot read the comments of ##{number}: #{err.strip}"]) unless status.success?
  JSON.parse(out).flatten(1)
rescue JSON::ParserError, SystemCallError => e
  refuse(["cannot read the comments of ##{number}: #{e.class}"])
end

# The comment's fields, or nil when it is no report. "missing" names the fields that are absent or given twice.
def record(comment)
  lines = comment["body"].to_s.split("\n").map(&:strip)
  heading = lines.first(6).find { |line| HEADING.match?(line) }
  return unless heading

  found = FIELDS.transform_values { |pattern| lines.map { |line| line[pattern, 1] }.compact }
  found["head"] = heading.scan(/\bhead ([0-9a-f]{40})\b/).flatten
  found.transform_values(&:first).merge("url" => comment["html_url"],
                                        "missing" => found.reject { |_, values| values.size == 1 }.keys)
end

def approved?(record)
  record["severe"].to_i.zero? && record["remaining"] == "no" && record["verdict"] == "Approved"
end

# The reasons the records on the head itself give: one that disagrees, or a co-primary with none.
def reasons_on_head(on_head, here)
  reasons = on_head.reject { |record| approved?(record) }.map do |record|
    "#{record['reviewer']} did not approve this head: #{record['url']}"
  end
  reasons << "no record by #{GROK} on this head" unless here.include?(GROK)
  reasons << "no record by #{WONDER} or #{SPARK} on this head" if [WONDER, SPARK].none? { |id| here.include?(id) }
  reasons
end

def reasons_against(records, sha)
  unreadable, readable = records.partition { |record| record["missing"].any? }
  on_head = readable.select { |record| record["head"] == sha }
  here = on_head.map { |record| record["reviewer"] }
  absent = readable.map { |record| record["reviewer"] }.uniq - here
  absent.delete(SPARK) if here.include?(WONDER)

  unreadable.map { |record| "cannot read #{record['missing'].join(', ')} in #{record['url']}" } +
    absent.map { |reviewer| "#{reviewer} reviewed an earlier head but not this one" } +
    reasons_on_head(on_head, here)
end

number, sha = ARGV
unless ARGV.size == 2 && number.match?(/\A\d+\z/) && sha.match?(/\A[0-9a-f]{40}\z/)
  warn "usage: check-approvals.rb PR SHA (the full 40-character head)"
  exit 2
end

records = fetch_comments(number).select { |comment| TRUSTED.include?(comment["author_association"]) }
records = records.map { |comment| record(comment) }.compact
reasons = reasons_against(records, sha)
refuse(reasons) if reasons.any?

approvals = records.select { |record| record["head"] == sha }.map { |record| record["reviewer"] }.uniq
puts "check-approvals: ##{number} approved at #{sha} by #{approvals.join(', ')}"
