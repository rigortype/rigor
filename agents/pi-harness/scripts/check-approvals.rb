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
#
# What counts as a report is read loosely, and what counts as a record strictly. Any comment with a line that
# looks like a report's heading, counts, `Severe remaining` or verdict, whatever Markdown is around it, must be a
# full record whose every such line parses and agrees; otherwise it refuses the landing. So a report in another
# shape holds the PR for a human instead of being passed over (#4460 has one with two severe findings).
#
# Only comments by an owner, member or collaborator count: anyone can comment on a public repository. The
# records are as honest as whoever posted them: this proves neither which model wrote a report nor that the
# reviewer's tier fits the PR. An objection in prose, or in a formal GitHub review, is not seen.
#
# Exit status: 0 approved, 10 not approved, 2 usage error, 3 the check itself failed. Ruby's own failures exit
# 1, so 10 is never one of them.

require "json"
require "open3"

GROK = "xai/grok-4.6"
WONDER = "acp/muse-wonder"
SPARK = "acp/muse-spark"
TRUSTED = %w[OWNER MEMBER COLLABORATOR].freeze
# The rule bin/land-pr counts reports by: such a line among the comment's first six.
HEADING = /\A[#* ]*Review report [0-9]{1,2}(?:[^0-9]|\z)/

# Each field: the lines that claim to give it, tried on every rendering of a line (`renderings`), and the form
# that gives its value, read from the plain one only. A claim with no value makes the record unclear. The
# report's own verdict line (`Verdict (head <sha>): …`) gives two fields.
REPORT_VERDICT = /\Averdict \(head/i
FIELDS = {
  "heading" => [/\A(?:\d\W+)?review report\b/i, /\AReview report \d{1,2}\b.*\bhead ([0-9a-f]{40})\b/],
  "reviewer" => [/\Areviewer:/i, %r{\AReviewer: ([\w.-]+/[\w.-]+?)(?::\w+)?\z}],
  "severe" => [/\Asevere\W*\d|severe\W*\d+\W+(?:moderate|minor|nit)/i,
               /\ASevere (\d+) \| Moderate \d+ \| Minor \d+ \| Nit \d+/i],
  "remaining" => [/\Asevere (?:\w+ )?remaining|severe (?:\w+ )?remaining\W*(?:yes|no)\b/i,
                  /\ASevere remaining: (yes|no)\b/i],
  "report head" => [REPORT_VERDICT, /\AVerdict \(head ([0-9a-f]{40})\b/i],
  "verdict" => [/\Averdict\b(?!\ \(head)|\bverdict:|\Aapproved\W*\z|
                 \A(?:(?:overall|final|result|status|conclusion|verdict)\b\W*)*(?:needs\ (?:a\ )?fix|not\ approved)/ix,
                /\A(?:Verdict: )?(Approved|Needs fix)\.?\z/i]
}.freeze

class CheckFailed < StandardError; end

def fetch_comments(number)
  out, err, status = Open3.capture3("gh", "api", "--paginate", "--slurp",
                                    "repos/rigortype/rigor/issues/#{number}/comments?per_page=100")
  # The locale may not be UTF-8, and then `out` is not tagged as what GitHub sends.
  raise CheckFailed, "cannot read the comments of ##{number}: #{utf8(err).strip}" unless status.success?

  JSON.parse(utf8(out)).flatten(1)
end

def utf8(text)
  text.dup.force_encoding(Encoding::UTF_8).scrub
end

# A line without its Markdown: emphasis, code and quote marks anywhere, then a heading or list marker in front.
def plain(line)
  line.gsub(/[*_`>#~]/, "").sub(/\A\s*(?:[-+]\s+|\d+[.)]\s+)*/, "").strip
end

# The ways a line may read to a person: plain, from its first word (past an emoji, a checkbox or a table mark),
# and the same with each HTML tag a blank. They only add claims, so a mark or a stray `<` hides nothing.
def renderings(line)
  [line, line.gsub(%r{</?\w[^>]*>}, " ")].map { |text| plain(text) }
                                         .flat_map { |text| [text, text.sub(/\A[^\p{L}\p{N}]+/, "")] }
end

# The distinct values the lines give for one field; a line that claims it in another form gives nil.
def values(raw, claim, form)
  raw.select { |line| renderings(line).any?(claim) }.map { |line| plain(line)[form, 1] }.uniq
end

# The comment's fields, or nil when nothing in it looks like a report (a `Reviewer:` line alone does not).
def record(comment)
  raw = comment["body"].to_s.split(/\r?\n/)
  lines = raw.map { |line| plain(line) }
  found = FIELDS.transform_values { |claim, form| values(raw, claim, form) }
  return if (found.keys - ["reviewer"]).all? { |name| found[name].empty? }

  found.transform_values(&:first).merge("url" => comment["html_url"], "unclear" => unclear(found, raw, lines))
end

# The fields that are absent, in another form, given with two values, or at odds with the pasted report.
def unclear(found, raw, lines)
  names = found.reject { |_, given| given.size == 1 && given.first }.keys
  names << "heading" if raw.first(6).grep(HEADING).empty?
  names << "report head" if found["heading"] != found["report head"]
  names << "verdict" if rejected_in_words?(lines) && found["verdict"].compact.map(&:downcase).include?("approved")
  names.uniq
end

# Whether the report's one-line verdict itself asks for a fix.
def rejected_in_words?(lines)
  lines.any? { |line| REPORT_VERDICT.match?(line) && line.match?(/\bneeds (?:a )?fix|\bnot approved/i) }
end

def approved?(record)
  record["severe"].to_i.zero? && record["remaining"].casecmp?("no") && record["verdict"].casecmp?("approved")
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
  unclear, readable = records.partition { |record| record["unclear"].any? }
  on_head = readable.select { |record| record["heading"] == sha }
  here = on_head.map { |record| record["reviewer"] }
  absent = readable.map { |record| record["reviewer"] }.uniq - here
  absent.delete(SPARK) if here.include?(WONDER)

  unclear.map { |record| "not a clear review record (#{record['unclear'].join(', ')}): #{record['url']}" } +
    absent.map { |reviewer| "#{reviewer} reviewed an earlier head but not this one" } +
    reasons_on_head(on_head, here)
end

def check(number, sha)
  trusted = fetch_comments(number).select { |comment| TRUSTED.include?(comment["author_association"]) }
  records = trusted.map { |comment| record(comment) }.compact
  reasons = reasons_against(records, sha)
  if reasons.any?
    warn "check-approvals: ##{number} is not approved at #{sha}:", *reasons.map { |reason| "  #{reason}" }
    exit 10
  end

  approvals = records.select { |record| record["heading"] == sha }.map { |record| record["reviewer"] }.uniq
  puts "check-approvals: ##{number} approved at #{sha} by #{approvals.join(', ')}"
end

number, sha = ARGV
unless ARGV.size == 2 && number.match?(/\A\d+\z/) && sha.match?(/\A[0-9a-f]{40}\z/)
  warn "usage: check-approvals.rb PR SHA (the full 40-character head)"
  exit 2
end

begin
  check(number, sha)
rescue StandardError => e
  warn "check-approvals: the check failed: #{e.message} (#{e.class})"
  exit 3
end
