# frozen_string_literal: true

require "date"
require "json"
require "open3"

# ADR-133: an ADR's status block is its decision and its pointers. This file holds the shape the gate
# (spec/docs/adr_status_spec.rb) checks, the README cell it generates, and the conversion of a legacy ADR
# to that shape (WD5 step 2). The gate runs offline; only `convert` asks GitHub, to keep pull requests and
# closed issues out of `Tracked in`.
#
#   ruby tool/adr_status.rb convert N [N ...] [--date N=YYYY-MM-DD] [--offline]
#   ruby tool/adr_status.rb index        # regenerate the README cells of every converted ADR
#   ruby tool/adr_status.rb check N      # print the gate's findings for one ADR
module AdrStatus
  ROOT = File.expand_path("..", __dir__)
  ADR_GLOB = File.join(ROOT, "docs/adr/[0-9]*.md")
  README = File.join(ROOT, "docs/adr/README.md")
  AGENTS_MD = File.join(ROOT, "AGENTS.md")
  # One ADR number per line; `#` starts a comment. Every ADR not yet in ADR-133's shape is listed. Against
  # the corpus the gate enforces that it only shrinks: it fails a listed ADR that is already converted and an
  # unlisted one that is not. Re-listing an ADR means reverting its file too, which a reviewer sees.
  LEGACY_LIST = File.join(ROOT, "tool/adr_status_legacy.txt")

  STATUS_WORDS = %w[Accepted Proposed Superseded].freeze
  # WD1: the decision word and the date the word was set, optionally the whole-document successor, as a link
  # or plain.
  SUCCESSOR = /(?: Superseded by (?:\[ADR-(\d+)\]\((\d+)-[^)]+\.md\)|ADR-(\d+))\.)?/
  STATUS_LINE = /\AStatus: \*\*(Accepted|Proposed|Superseded), (\d{4}-\d{2}-\d{2})\.\*\*#{SUCCESSOR}\z/
  # WD2: issue numbers or milestone links, optionally keyed by working decision or slice; no state words.
  MILESTONE = %r{\[v\d+(?:\.\d+)*\]\(https://github\.com/rigortype/rigor/milestone/\d+\)}
  TRACKED_ITEM = /(?:(?:WD\d+|slice [0-9A-Za-z]+) )?(?:#\d+|#{MILESTONE})/
  TRACKED_LINE = /\ATracked in: #{TRACKED_ITEM}(?:[,;] #{TRACKED_ITEM})*\.\z/
  # What else a converted status block may hold (WD1): grounding in the corpus's spellings ("Grounding:",
  # "Grounding survey:", "**Grounding**"), ADR-49's archetype and stakes tags, and a grounding list whose
  # items are separated by blank lines.
  GROUNDING_PARAGRAPH = /\A\W*Grounding\b/
  TAG_PARAGRAPH = /\A(?:- )?(?:ADR-49 )?(?:[Aa]rchetype|Stakes)\b/
  LIST_ITEM = /\A\s*(?:[-*]|\d+\.) /
  # The legacy header shapes the corpus writes: `Status: …` and ADR-60's list item `- Status: …`.
  LEGACY_HEADER = /\A(?:- )?(?:\*\*)?Status(?:\*\*)?:\s*/
  # ADR-49's in-place mark, at any indent (a mark inside a list item is indented). Its target is read from
  # the rest of that one line only.
  PARTIAL_MARK = /^\s*> \*\*Partially superseded by\b(.*)$/
  PARTIAL_SUPERSEDES = /\bpartially supersedes \[?ADR-(\d+)\b/i
  DATED_HEADING = /\A#+ Amendment\b/
  # ADR-133 § Amendment 2026-12-02 (A1): an ADR keeps no progress history of its own, at any heading level.
  HISTORY_HEADING = /\A#+ Status as of\b/

  # WD4 item 4. A Rigor reference is a `#N` that no other tracker's word precedes, or a link into
  # rigortype/rigor; the phrases are only the ones that state an issue's state.
  RIGOR_REFERENCE = %r{(?<!Bug |Feature |Misc )(?<![\w/&])#\d{2,}\b|rigortype/rigor/(?:issues|pull)/\d+}
  OPEN_STATE_PHRASE = /\b(?:stays open|remains open|is next|not yet)\b/i

  Adr = Struct.new(:number, :path, :lines, :block_range, keyword_init: true) do
    def text = lines.join("\n")

    # The status block: every line between the title and the first `##` heading.
    def block = lines[block_range]

    def paragraphs = AdrStatus.paragraphs(block)

    def status_line = paragraphs.first&.join(" ")

    def wd1_match = status_line && STATUS_LINE.match(status_line)

    def successor
      m = wd1_match
      m && (m[3] || m[5])&.then { |n| Integer(n, 10) }
    end

    def slug = File.basename(path)
  end

  module_function

  def load(path)
    lines = File.read(path, encoding: "utf-8").split("\n", -1)
    lines.pop if lines.last == ""
    first_heading = lines.each_index.find { |i| i.positive? && lines[i].start_with?("## ") } || lines.size
    Adr.new(number: File.basename(path)[/\A\d+/].to_i, path: path, lines: lines, block_range: 1...first_heading)
  end

  def corpus
    Dir[ADR_GLOB].map { |path| load(path) }.sort_by(&:number).to_h { |adr| [adr.number, adr] }
  end

  def legacy_numbers(path = LEGACY_LIST)
    File.read(path, encoding: "utf-8").each_line.filter_map do |line|
      entry = line.sub(/#.*/, "").strip
      Integer(entry, 10) unless entry.empty?
    end
  end

  def paragraphs(lines)
    lines.slice_when { |a, b| a.strip.empty? || b.strip.empty? }.map { |group| group.reject { |l| l.strip.empty? } }
         .reject(&:empty?)
  end

  # Splits the paragraphs after the status line into the ones WD1 lets a converted status block keep
  # (grounding, tags, a grounding list's items) and the rest.
  def partition_status_paragraphs(paras)
    kept = []
    moved = []
    # A loose list is kept only as the list a grounding paragraph opens with a trailing colon, so a list
    # cannot carry progress into the block behind an unrelated "Grounding:" line.
    list_open = false
    paras.each do |para|
      head = para.first
      grounding = head.match?(GROUNDING_PARAGRAPH) || head.match?(TAG_PARAGRAPH)
      keep = grounding || (list_open && head.match?(LIST_ITEM))
      (keep ? kept : moved) << para
      list_open = (grounding && para.last.rstrip.end_with?(":")) || (list_open && keep && !grounding)
    end
    [kept, moved]
  end

  # ADR-133 § Amendment 2026-12-02 (A2): a proposal reads `Proposed` in its Draft PR and must not land. The gate
  # passes `Proposed` only where nothing can land from: a draft `pull_request` run in CI, or a local run outside
  # Actions. Every other CI run that executes the gate fails it, the ready PR run included, so the attestation
  # the merge queue reuses is never green for a `Proposed` ADR.
  def proposed_allowed?
    return true unless ENV.fetch("GITHUB_ACTIONS", nil) == "true"
    return false unless ENV.fetch("GITHUB_EVENT_NAME", nil) == "pull_request"

    path = ENV.fetch("GITHUB_EVENT_PATH", nil)
    return false unless path && File.file?(path)

    JSON.parse(File.read(path)).dig("pull_request", "draft") == true
  rescue JSON::ParserError
    false
  end

  # WD4 item 1. Status first; then at most one `Tracked in:` paragraph; everything else grounding.
  def shape_errors(adr, allow_proposed: proposed_allowed?)
    paras = adr.paragraphs
    return ["no status block"] if paras.empty?

    errors = status_line_errors(adr, allow_proposed: allow_proposed)
    rest = paras.drop(1)
    tracked, rest = rest.partition { |para| para.first.start_with?("Tracked in:") }
    errors << "more than one `Tracked in:` paragraph" if tracked.size > 1
    tracked.each do |para|
      errors << "`Tracked in:` holds something other than issue or milestone pointers" \
        unless TRACKED_LINE.match?(para.join(" "))
    end
    _, stray = partition_status_paragraphs(rest)
    stray.each do |para|
      errors << "the status block holds a paragraph that is neither `Tracked in:` nor grounding: " \
                "#{para.first[0, 60].inspect}"
    end
    errors
  end

  def status_line_errors(adr, allow_proposed: proposed_allowed?)
    m = adr.wd1_match
    return ["the status line is not WD1's `Status: **<Accepted|Proposed|Superseded>, <YYYY-MM-DD>.**`"] unless m

    errors = []
    # ADR-133 § Amendment 2026-12-02 (A2): a proposal stays in its Draft PR; master holds only decided ADRs.
    if !allow_proposed && m[1] == "Proposed"
      errors << "a Proposed ADR outside a Draft PR; it lands only once the maintainer decides (Accepted)"
    end
    if history_heading?(adr)
      errors << "a `Status as of` section: the history of what landed belongs to git and the issues"
    end
    errors << "#{m[2]} is not a calendar date" unless Date.valid_date?(*m[2].split("-").map { |s| Integer(s, 10) })
    errors << "only a Superseded ADR names a successor" if adr.successor && m[1] != "Superseded"
    errors << "the successor link names ADR-#{m[3]} but points at #{m[4]}-…" if m[3] && m[3] != m[4]
    errors
  end

  def converted?(adr) = shape_errors(adr, allow_proposed: true).empty?

  # A `Status as of` heading at any level, outside fenced code.
  def history_heading?(adr)
    fenced = false
    adr.lines.any? do |line|
      fenced = !fenced if line.start_with?("```")
      !fenced && line.match?(HISTORY_HEADING)
    end
  end

  # The text after "Partially superseded by" in each in-place mark. A target that wraps to the mark's next
  # blockquote line is read from there.
  def mark_targets(adr)
    adr.lines.each_with_index.filter_map do |line, i|
      next unless (m = line.match(PARTIAL_MARK))

      rest = m[1].strip
      rest = adr.lines[i + 1].to_s.sub(/\A\s*>\s?/, "").strip if rest.empty?
      rest
    end
  end

  # One mark target as an ADR number, or as the name of the non-ADR contract document ADR-49 allows, cut at
  # the end of its phrase. nil when it names neither: an in-document pointer ("the bullet below").
  def resolve_mark(rest)
    if (n = rest[/\A\[?ADR-(\d+)/, 1])
      Integer(n, 10)
    else
      target = rest.split(/\*\*| \(/).first.to_s.strip.sub(/[.:;,]\z/, "")
      target if target.match?(/\.md\b|`[^`]+`|\u00a7/)
    end
  end

  def partial_marks(adr) = mark_targets(adr).filter_map { |rest| resolve_mark(rest) }.uniq

  # Marks whose target names neither an ADR nor a document; the gate fails them on a converted ADR.
  def unreadable_marks(adr) = mark_targets(adr).reject { |rest| resolve_mark(rest) }

  def sort_names(names) = names.grep(Integer).sort + names.grep(String).sort

  def join_names(names)
    names = names.map { |n| n.is_a?(Integer) ? "ADR-#{n}" : n }
    names.size <= 1 ? names.join : "#{names[0..-2].join(', ')} and #{names[-1]}"
  end

  # WD4 item 2: the README cell, derived from the status line and the supersession marks on both sides.
  def render_cell(adr, all)
    m = adr.wd1_match or raise ArgumentError, "ADR-#{adr.number} is not in WD1 shape"
    parts = ["#{m[1]}, #{m[2]}"]
    parts << "superseded by ADR-#{adr.successor}" if adr.successor
    by = sort_names(partial_marks(adr))
    parts << "partially superseded by #{join_names(by)}" unless by.empty?
    supersedes = all.values.select { |other| partial_marks(other).include?(adr.number) }.map(&:number).sort
    parts << "partially supersedes #{join_names(supersedes)}" unless supersedes.empty?
    parts.join("; ")
  end

  # WD4 item 3, for every pair with a converted side, in both directions.
  def symmetry_errors(all, legacy)
    errors = []
    all.each_value do |adr|
      partial_marks(adr).grep(Integer).each do |target|
        other = all[target]
        next if other.nil? || (legacy.include?(adr.number) && legacy.include?(target))
        next if other.text.match?(/\bADR-#{adr.number}\b/)

        errors << "ADR-#{adr.number} is marked partially superseded by ADR-#{target}, which never names ADR-#{adr.number}"
      end
      body_text(adr).scan(PARTIAL_SUPERSEDES).flatten.map { |n| Integer(n, 10) }.uniq.each do |target|
        other = all[target]
        next if other.nil? || (legacy.include?(adr.number) && legacy.include?(target))
        next if partial_marks(other).include?(adr.number)

        errors << "ADR-#{adr.number} says it partially supersedes ADR-#{target}, which carries no mark naming it"
      end
    end
    errors
  end

  # The whole file outside fenced code, with inline code spans blanked, as [dated?, line] pairs. A line is
  # dated when it sits under an `Amendment` heading at any level.
  def body_lines(adr)
    headings = {}
    fenced = false
    adr.lines.drop(1).filter_map do |line|
      if line.start_with?("```")
        fenced = !fenced
        next
      end
      next if fenced

      if (level = line[/\A(#+) /, 1]&.size)
        headings.delete_if { |l, _| l >= level }
        headings[level] = line
      end
      [headings.values.any? { |heading| heading.match?(DATED_HEADING) }, line.gsub(/`[^`]*`/, "``")]
    end
  end

  def body_text(adr) = body_lines(adr).map(&:last).join("\n")

  # WD4 item 4: sentences outside the dated sections, the status block's grounding included, that pair a
  # Rigor reference with an open-state phrase.
  def lint_hits(adr)
    paragraphs = body_lines(adr).reject(&:first).chunk_while { |(_, a), (_, b)| !a.strip.empty? && !b.strip.empty? }
    paragraphs.flat_map do |para|
      para.map(&:last).join(" ").split(/(?<=[.!?])\s+/).select do |sentence|
        sentence.match?(RIGOR_REFERENCE) && sentence.match?(OPEN_STATE_PHRASE)
      end
    end
  end

  # WD4 item 5: AGENTS.md's premise list names only decided ADRs.
  def premise_errors(all, legacy, agents_md = AGENTS_MD)
    File.read(agents_md, encoding: "utf-8").scan(%r{^- \[ADR-(\d+)\]\(docs/adr/}).flatten.filter_map do |n|
      adr = all[Integer(n, 10)]
      next if adr.nil? || legacy.include?(adr.number)
      next if adr.wd1_match && adr.wd1_match[1] == "Accepted"

      "AGENTS.md lists ADR-#{adr.number} as a premise, but it is not Accepted"
    end
  end

  def readme_cells(readme = README)
    File.read(readme, encoding: "utf-8").each_line.filter_map do |line|
      m = line.chomp.match(/^\| ADR-(\d+) \| (\[.+?\]\(\d+-[^)]+\.md\)) \|(.*)\|\s*$/) or next
      [Integer(m[1], 10), m[3].strip]
    end.to_h
  end

  # Rewrites the cell of every converted ADR's row, empty cells included. Returns the converted ADRs that
  # have no row to rewrite.
  def write_index(all, legacy, readme = README)
    text = File.read(readme, encoding: "utf-8")
    missing = []
    all.each_value do |adr|
      next if legacy.include?(adr.number) || !converted?(adr)

      row = /^(\| ADR-#{adr.number} \| \[.+?\]\(\d+-[^)]+\.md\) \|)[^\n]*$/
      if text.match?(row)
        cell = render_cell(adr, all)
        text = text.sub(row) { "#{Regexp.last_match(1)} #{cell} |" }
      else
        missing << adr.number
      end
    end
    File.write(readme, text)
    missing
  end

  # --- conversion (WD5 step 2) ---------------------------------------------------------------------------

  Conversion = Struct.new(:number, :word, :date, :date_confirmed, :tracked, :kept, :moved, :superseded_by,
                          :offline, keyword_init: true)

  # The status word a legacy file's text carries: its header paragraph's first word, or, in the older
  # `## Status` form, the first word under that heading.
  def legacy_status_word(text)
    lines = text.split("\n")
    header = if (i = lines.index { |line| line.match?(LEGACY_HEADER) })
               paragraphs(lines[i..]).first.join(" ")
             elsif (i = lines.index { |line| line.match?(/\A## Status\s*\z/) })
               paragraphs(lines[(i + 1)..]).first&.join(" ")
             end
    plain = header.to_s.delete("*")
    # Case-insensitive: before 2026-06-01 some headers wrote "accepted".
    STATUS_WORDS.filter_map { |w| (i = plain =~ /\b#{w}\b/i) && [i, w] }.min&.last
  end

  def plan_conversion(adr, all, legacy: legacy_numbers, date_override: nil, offline: false, issue_state: nil)
    raise ArgumentError, "ADR-#{adr.number} is not on the legacy list" unless legacy.include?(adr.number)
    raise ArgumentError, "ADR-#{adr.number} is already converted" if converted?(adr)
    if legacy_status_word(adr.text) == "Proposed"
      raise ArgumentError, "ADR-#{adr.number} is Proposed: the maintainer accepts or withdraws it first (#3506)"
    end

    header_index = adr.block.index { |line| line.match?(LEGACY_HEADER) } or
      raise ArgumentError, "ADR-#{adr.number} has no Status: header"
    plain = paragraphs(adr.block[header_index..]).first.join(" ").delete("*").sub(LEGACY_HEADER, "")
    # The word the header opens with, not the first word of the list: ADR-111 reads "Superseded … it was a
    # Proposed recommendation".
    word = legacy_status_word(adr.text) or raise ArgumentError, "ADR-#{adr.number}: no status word"
    superseded_by = word == "Superseded" ? plain[/ADR-(\d+)/, 1]&.then { |n| Integer(n, 10) } : nil
    if superseded_by && !all.key?(superseded_by)
      raise ArgumentError, "ADR-#{adr.number} names a successor, ADR-#{superseded_by}, that does not exist"
    end

    # A date is the decision's only when it sits next to the word ("Accepted, 2026-06-12", "Accepted
    # (2026-06-13)"); a date further on is an amendment or a landing, so it is proposed from git and flagged.
    adjacent = plain[/\A\W*#{word}(?:\s*\([^)]*\))?\W{0,4}(\d{4}-\d{2}-\d{2})/i, 1]
    date, confirmed =
      if date_override then [date_override, true]
      elsif adjacent then [adjacent, true]
      else [git_status_date(adr, word), false]
      end

    kept, moved = partition_status_paragraphs(adr.paragraphs)
    # ADR-49 tags written as items of a tight status list (ADR-60's `- Archetype:` / `- Stakes:`) stay too;
    # git keeps the whole list.
    tags = adr.paragraphs.first.slice_before { |line| line.start_with?("- ") }
              .select { |item| item.first.match?(/\A- (?:Archetype|Stakes)\b/) }.flatten
    kept.unshift(tags) unless tags.empty?
    numbers = moved.flatten.join(" ").scan(%r{(?<!PR )(?<!Bug |Feature |Misc )(?<![\w/&])#(\d{2,})\b}).flatten.uniq
    issue_state ||= method(:open_issue?)
    tracked = offline ? numbers : numbers.select { |n| issue_state.call(n) }
    Conversion.new(number: adr.number, word: word, date: date, date_confirmed: confirmed, tracked: tracked,
                   kept: kept, moved: moved, superseded_by: superseded_by, offline: offline)
  end

  # The date of the commit that set the file's current status word: the oldest commit after which every
  # later version carries that word. A reformat that only moved the word (2026-06-01's `## Status` →
  # `Status:`) does not change the word, so it does not count. Known limit: the walk is linear, and
  # `--follow` omits merge commits, so a merge that alone restores the word is not dated (no ADR does this;
  # every git date is flagged for confirmation anyway).
  def git_status_date(adr, word, root: ROOT)
    relative = adr.path.delete_prefix("#{root}/")
    # --follow carries the walk across a rename; each commit reports the path the file had then.
    log, = Open3.capture2("git", "-C", root, "log", "--follow", "--format=@%H %as", "--name-only", "--", relative)
    commits = log.split(/^@/).reject(&:empty?).map do |entry|
      head, *paths = entry.split("\n").reject(&:empty?)
      [*head.split, paths.first]
    end
    since = nil
    commits.reverse_each do |sha, date, path|
      text, status = Open3.capture2("git", "-C", root, "show", "#{sha}:#{path}", err: File::NULL)
      next unless status.success?

      current = legacy_status_word(text)
      since = nil unless current == word
      since ||= date if current == word
    end
    since || Time.now.strftime("%F")
  end

  # Open issue: true. A pull request, a closed issue, or a number GitHub does not know: false.
  def open_issue?(number)
    out, err, status = Open3.capture3("gh", "api", "repos/rigortype/rigor/issues/#{number}", "--jq",
                                      "[(.pull_request != null), .state] | @tsv")
    return false if !status.success? && err.match?(/HTTP 404|Not Found/)
    raise "gh failed for ##{number}: #{err.strip}" unless status.success?

    is_pr, state = out.strip.split("\t")
    is_pr == "false" && state == "open"
  end

  def apply_conversion(adr, plan, all)
    status = "Status: **#{plan.word}, #{plan.date}.**"
    if plan.superseded_by
      target = all.fetch(plan.superseded_by)
      status += " Superseded by [ADR-#{target.number}](#{target.slug})."
    end
    block = [status, ""]
    block += ["Tracked in: #{plan.tracked.map { |n| "##{n}" }.join(', ')}.", ""] unless plan.tracked.empty?
    plan.kept.each { |para| block += para + [""] }
    # A1: the rest of the old block is removed, not kept as dated history; `report` prints it so the person
    # converting copies its decision text into a `## Summary`, and git keeps the whole of it.
    lines = [adr.lines.first, ""] + block + adr.lines[adr.block_range.end..]
    File.write(adr.path, "#{lines.join("\n")}\n")
  end

  def remove_from_legacy(numbers, path = LEGACY_LIST)
    kept = File.read(path, encoding: "utf-8").each_line.reject do |line|
      entry = line.sub(/#.*/, "").strip
      !entry.empty? && numbers.include?(Integer(entry, 10))
    end
    File.write(path, kept.join)
  end

  def parse_options(argv)
    options = { offline: !argv.delete("--offline").nil?, dates: {} }
    while (i = argv.index("--date"))
      argv.delete_at(i)
      number, date = argv.delete_at(i).split("=")
      options[:dates][Integer(number, 10)] = date
    end
    options
  end

  # Plans every ADR first, asking GitHub as it goes, and writes nothing until every plan succeeded.
  def convert(numbers, options)
    all = corpus
    legacy = legacy_numbers
    plans = numbers.map do |n|
      plan_conversion(all.fetch(n), all, legacy: legacy, date_override: options[:dates][n], offline: options[:offline])
    end
    plans.each { |plan| apply_conversion(all.fetch(plan.number), plan, all) }
    remove_from_legacy(numbers)
    converted = corpus
    missing = write_index(converted, legacy_numbers)
    plans.each { |plan| report(plan, converted.fetch(plan.number)) }
    warn "no README row for ADR-#{missing.join(', ADR-')}" unless missing.empty?
    warn "--offline: Tracked in may hold pull requests and closed issues; prune it by hand" if options[:offline]
  end

  def cli(argv)
    command = argv.shift
    options = parse_options(argv)
    case command
    when "convert" then convert(argv.map { |n| Integer(n, 10) }, options)
    when "index"
      missing = write_index(corpus, legacy_numbers)
      warn "no README row for ADR-#{missing.join(', ADR-')}" unless missing.empty?
    when "check"
      adr = corpus.fetch(Integer(argv.first, 10))
      puts(shape_errors(adr), lint_hits(adr).map { |s| "lint: #{s}" })
    else
      warn "usage: ruby tool/adr_status.rb convert N... | index | check N"
      exit 64
    end
  end

  def report(plan, converted)
    puts "ADR-#{plan.number}: #{plan.word}, #{plan.date}#{' (proposed from git; confirm)' unless plan.date_confirmed}; " \
         "tracked: #{plan.tracked.empty? ? 'none' : plan.tracked.map { |n| "##{n}" }.join(', ')}"
    shape_errors(converted).each { |error| puts "  shape: #{error}" }
    unless plan.moved.empty?
      puts "  removed status block (copy its decision text into ## Summary; git keeps it all):"
      plan.moved.each { |para| para.each { |line| puts "    | #{line}" } }
    end
    lint_hits(converted).each { |sentence| puts "  lint: #{sentence}" }
  end
end

AdrStatus.cli(ARGV.dup) if $PROGRAM_NAME == __FILE__
