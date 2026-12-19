# frozen_string_literal: true

require "spec_helper"

# Issue #3735 — {Rigor::Inference::Narrowing::RegexGroups}, a function of a regex source and its extended flag. CRuby is
# the oracle throughout: {#oracle} checks that the walk counts the groups as Ruby does, names them as `Regexp#names`
# does, that every match of the sample subjects sets each group and name the walk calls required, that no match sets
# any it calls never (issue #1476: inside a negative lookaround), and that some match leaves unset each one it calls
# optional.
RSpec.describe Rigor::Inference::Narrowing::RegexGroups do
  def analyze(source, extended: false) = described_class.analyze(source, extended: extended)
  def groups(source, extended: false) = described_class.required_indices(analyze(source, extended: extended)).to_a.sort

  # `{ key => status }` of `source`, or `:unread`.
  def statuses(source, extended: false) = analyze(source, extended: extended)&.statuses || :unread

  # The statuses of `source` after checking them against CRuby on `subjects`, of which one must match at least.
  def oracle(source, subjects, extended: false)
    regexp = Regexp.new(source, extended ? Regexp::EXTENDED : 0)
    analysis = analyze(source, extended: extended)
    return :unread if analysis.nil?

    matches = subjects.filter_map { |subject| regexp.match(subject) }
    expect(matches).not_to be_empty
    matches.each do |m|
      expect_required_set(source, analysis, m)
      expect_never_unset(source, analysis, m)
    end
    expect_optional_unset(source, analysis, matches)
    analysis.statuses
  end

  def expect_required_set(source, analysis, match)
    expect(analysis.count).to eq(match.size - 1) unless analysis.count.nil?
    analysis.statuses.each do |key, status|
      expect(match[key]).not_to be_nil, "#{source}: #{key} on #{match[0].inspect}" if status == :required
    end
  end

  # Issue #1476 — a group or name the walk calls never set must read nil on every sample match: a negative
  # lookaround never participates, whatever surrounds it.
  def expect_never_unset(source, analysis, match)
    analysis.statuses.each do |key, status|
      expect(match[key]).to be_nil, "#{source}: #{key} is set on #{match[0].inspect}" if status == :never
    end
  end

  def expect_optional_unset(source, analysis, matches)
    analysis.statuses.each do |key, status|
      next unless status == :optional

      expect(matches.any? { |m| m[key].nil? }).to be(true), "#{source}: #{key} is set on every sample"
    end
  end

  # Redmine's `ApplicationHelper::LINKS_RE` (app/helpers/application_helper.rb), an extended pattern with comments of
  # neither kind, `\#` escapes and a POSIX bracket.
  def links_re_source
    <<~'RE'
      <a( [^>]+?)?>(?<tag_content>.*?)</a>|
      (?<leading>[\s\(,\-\[\>]|^)
      (?<esc>!)?
      (?<project_prefix>(?<project_identifier>[a-z0-9\-_]+):)?
      (?<prefix>attachment|document|version|forum|news|message|project|commit|source|export|user)?
      (
      (
      (?<sep1>\#\#?)|
      (
      (?<repo_prefix>(?<repo_identifier>[a-z0-9\-_]+)\|)?
      (?<sep2>r)
      )
      )
      (
      (?<identifier1>((\d)+|(note)))
      (?<comment_suffix>
      (\#note)?
      -(?<comment_id>\d+)
      )?
      )|
      (
      (?<sep3>:)
      (?<identifier2>[^"\s<>][^\s<>]*?|"[^"]+?")
      )|
      (
      (?<sep4>@)
      (?<identifier3>[A-Za-z0-9_\-@\.]*?)
      )
      )
      (?=
      (?=[[:punct:]][^A-Za-z0-9_/])|
      ,|
      \s|
      \]|
      <|
      $)
    RE
  end

  describe ".required_indices" do
    it "counts every plain group of a pattern with no quantifier or alternation" do
      expect(groups("(a)(b)")).to eq([1, 2])
      expect(groups("(x(y))")).to eq([1, 2])
      expect(groups("")).to eq([])
    end

    it "drops a group an optional quantifier applies to, with its descendants" do
      expect(groups("(a)?(b)")).to eq([2])
      expect(groups("(a)*b")).to eq([])
      expect(groups("((a)(b))?")).to eq([])
      expect(groups("(a)*?")).to eq([])
      expect(groups("(a)??")).to eq([])
      expect(groups("(a)*+")).to eq([])
    end

    it "drops a group a zero-permitting brace quantifier applies to" do
      expect(groups("(a){0,2}")).to eq([])
      expect(groups("(a){0}")).to eq([])
      expect(groups("(a){,2}")).to eq([])
    end

    it "keeps a group a `+` or a non-zero brace quantifier applies to, and braces that are literal" do
      expect(groups("(a)+")).to eq([1])
      expect(groups("(a){1,2}")).to eq([1])
      expect(groups("(a){,}")).to eq([1])
      expect(groups("(a){x}")).to eq([1])
    end

    it "drops every group of a pattern with a top-level alternation" do
      expect(groups("(a)|(b)")).to eq([])
      expect(groups("a|(b)")).to eq([])
      expect(groups("(a)|b")).to eq([])
    end

    it "keeps a group that holds an alternation but drops the groups inside its branches" do
      expect(groups("(a|b)")).to eq([1])
      expect(groups("(a|(b))")).to eq([1])
      expect(groups("((a)|b)(c)")).to eq([1, 3])
      expect(groups("(a(b|c))")).to eq([1, 2])
    end

    it "does not count groups that do not capture" do
      expect(groups("(?:x)(y)")).to eq([1])
      expect(groups("(?=(x))y")).to eq([1])
      expect(groups("(?<=x)(y)")).to eq([1])
      expect(groups("(?<!x)(y)")).to eq([1])
      expect(groups("(?>x)(y)")).to eq([1])
      expect(groups("(?i)(a)")).to eq([1])
      expect(groups("(a(?:b|c))")).to eq([1])
    end

    it "counts only the named groups once the pattern has one, with either spelling" do
      expect(groups("(?<n>a)(b)")).to eq([1])
      expect(groups("(?'n'a)(b)")).to eq([1])
      expect(groups("(?<a>x)(?<b>y)")).to eq([1, 2])
      expect(groups("(?'n'a)(b)(c)")).to eq([1])
      expect(groups("\\(?<n>(a)")).to eq([1])
    end

    it "drops a group inside a negative lookahead or an absence group, which a match never sets" do
      expect(groups("(?!(a))b")).to eq([])
      expect(groups("(?!x)(b)")).to eq([1])
      expect(groups("(?~(a))b")).to eq([])
    end

    it "does not take a plain group for a named one because of a `'` or `<` after its first character" do
      expect(groups("(a')(b)")).to eq([1, 2])
      expect(groups("(a<b)(c)")).to eq([1, 2])
    end

    it "skips an escaped paren and a paren inside a character class" do
      expect(groups("\\((x)\\)")).to eq([1])
      expect(groups("[(](x)")).to eq([1])
      expect(groups("[]x](a)")).to eq([1])
      expect(groups("[^]x](a)")).to eq([1])
      expect(groups("[a\\]b](c)")).to eq([1])
      expect(oracle("[](](a)", ["(a"])).to eq(1 => :required)
      expect(oracle("[^]|](a)", [" a"])).to eq(1 => :required)
    end

    it "reads nothing from an unterminated class, a trailing escape or an unbalanced paren" do
      expect(statuses("(a)[(")).to eq(:unread)
      expect(statuses("(a)\\")).to eq(:unread)
      expect(statuses("[^")).to eq(:unread)
      expect(statuses("(a")).to eq(:unread)
      expect(statuses("a)(b)")).to eq(:unread)
      expect(groups("(a)[(")).to eq([])
    end
  end

  describe ".analyze" do
    it "counts the groups and tells a required group from an optional one" do
      expect(analyze("(x)?(y)")).to have_attributes(count: 2, statuses: { 1 => :optional, 2 => :required })
      expect(oracle("(a)(?:(b)|c)", %w[ab ac])).to eq(1 => :required, 2 => :optional)
      expect(oracle("((a)|b)c", %w[ac bc])).to eq(1 => :required, 2 => :optional)
      expect(oracle("(?!(a))b", %w[b])).to eq(1 => :never)
      expect(oracle("(?=(a))a", %w[a])).to eq(1 => :required)
    end

    it "does not call a group optional when its quantified body may match the empty string" do
      expect(oracle("([_a-z0-9]*)?x", %w[x ax])).to eq({})
      expect(oracle("(.*)?", ["", "a"])).to eq({})
      expect(oracle("(\\s*)?a", %w[a])).to eq({})
      expect(oracle("(a*)*b", %w[b ab])).to eq({})
      expect(oracle("(?:(b)(a*))?c", %w[c bc])).to eq(1 => :optional, 2 => :optional)
      expect(oracle("(?:(b)(a*)?)?c", %w[c bc])).to eq(1 => :optional, 2 => :optional)
      expect(oracle("(\\b)?x", %w[x])).to eq({})
      expect(oracle("(^)?x", %w[x])).to eq({})
      expect(oracle("((?=a))?a", %w[a])).to eq({})
    end

    it "does not call a group optional when its alternation branch may match the empty string" do
      expect(oracle("(a*)|b", %w[b a])).to eq({})
      expect(oracle("(a)|b*", %w[a b])).to eq(1 => :optional)
    end

    it "leaves a group inside an absence group unknown, whatever encloses it there" do
      expect(statuses("(?~(a))b")).to eq({})
      expect(statuses("(?~(a)|b)c")).to eq({})
      expect(statuses("(?~(a)?)c")).to eq({})
    end

    # Issue #1476 — a group inside a negative lookahead is never set, whatever surrounds it there: a quantifier,
    # a nesting group, an alternation inside, or a conditional. (A group inside a negative lookbehind is not a valid
    # pattern: Onigmo rejects the variable length, so no such group can ever be read.)
    it "calls a group inside a negative lookaround never set" do
      expect(oracle("(?!(a))?b", %w[b])).to eq(1 => :never)
      expect(oracle("(?!(x(y)))z", %w[z])).to eq(1 => :never, 2 => :never)
      expect(oracle("(?!(a)|(b))c", %w[c])).to eq(1 => :never, 2 => :never)
      expect(oracle("(?!((?(1)(a)|(b))))c", %w[c])).to eq(1 => :never, 2 => :never, 3 => :never)
      expect(oracle("(?!(?<n>a))b", %w[b])).to eq(1 => :never, "n" => :never)
    end

    it "vouches for a name every alternation branch defines, and for no other written-twice name" do
      expect(oracle("(?:\"(?<string>.*?)\")|(?:'(?<string>.*?)')", ["'x'", '"y"']))
        .to eq(1 => :optional, 2 => :optional, "string" => :required)
      expect(oracle("(?<n>\\d+)px|(?<n>\\d+)em", %w[3px 4em])).to eq(1 => :optional, 2 => :optional, "n" => :required)
      expect(oracle("(?<a>x)(?<a>y)?", %w[x xy])).to eq(1 => :required, 2 => :optional, "a" => :required)
      expect(oracle("(?<a>x)?(?<a>y)?", ["x", "y", ""])).to eq(1 => :optional, 2 => :optional, "a" => :optional)
      expect(oracle("(?<a>x)?(?<b>y)", %w[y])).to eq(1 => :optional, 2 => :required, "a" => :optional, "b" => :required)
      expect(oracle("(?<n>x)|(?!(?<n>y))z", %w[x z])).to eq(1 => :optional, 2 => :never, "n" => :optional)
      expect(oracle("(?!(?<n>a))(?!(?<n>b))c", %w[c])).to eq(1 => :never, 2 => :never, "n" => :never)
    end

    it "keeps no optional group in a pattern with a back-reference, which fails where its group is unset" do
      expect(oracle("\\A([\"'])?(.*)\\1\\z", ["'x'", "xy"])).to eq(2 => :required)
      expect(oracle("(a)?b\\1", %w[aba])).to eq({})
      expect(oracle("(?<q>a)?b\\k<q>", %w[aba])).to eq({})
      expect(oracle("(?<q>a)?b\\k'q'", %w[aba])).to eq({})
      expect(oracle("(a)|b\\1", %w[a])).to eq({})
      expect(oracle("(a)?(b)\\k<-1>", %w[bb abb])).to eq(2 => :required)
      expect(analyze("(a)?(b)(c)(d)(e)(f)(g)(h)(i)(j)\\10")).to have_attributes(count: 10)
      expect(statuses("(a)?(b)(c)(d)(e)(f)(g)(h)(i)(j)\\10").keys).not_to include(1)
      expect(oracle("^:(['\"])?(.+?)\\1?$|^(:)(.+)", [":'x'", ":x"])).to eq({})
    end

    it "keeps an octal escape inside a bracket class from counting as a back-reference" do
      expect(oracle("(a)?[\\1]", ["\u0001", "a\u0001"])).to eq(1 => :optional)
    end

    # Issue #4058 — `backreference?` reports the same escapes the walk drops statuses for.
    it "reports whether a pattern carries a back-reference escape outside a bracket class" do
      expect(described_class.backreference?("(?<m>a)?b\\k<m>")).to be(true)
      expect(described_class.backreference?("(a)?b\\1")).to be(true)
      expect(described_class.backreference?("(a)?[\\1]")).to be(false)
      expect(described_class.backreference?("(?<n>a)|(?<n>b)?")).to be(false)
    end

    it "keeps only the required groups and no count past an inline option group with no body" do
      expect(analyze("(x)(?i)y|z")).to have_attributes(count: nil, statuses: {})
      expect(analyze("(x)(?i)(y)?")).to have_attributes(count: nil, statuses: { 1 => :required })
      expect(analyze("(?i:(x)|y)")).to have_attributes(count: 1, statuses: { 1 => :optional })
    end

    # Issue #3742 — a conditional's condition captures nothing, so `(c)` after it is group 1; a group in
    # a branch is optional.
    it "reads a conditional group without counting its condition" do
      expect(analyze("(?(1)a|b)(c)")).to have_attributes(count: 1, statuses: { 1 => :required })
      expect(analyze("(a)?(?(1)b|c)(d)")).to have_attributes(count: 2, statuses: { 1 => :optional, 2 => :required })
    end

    it "reads nothing from a pattern whose groups it could misnumber or misjudge" do
      [
        "(a){2}?b", "(a)+{0}", "(a)(?#c)?b", "(a)|[[b](]", "(?(?=(a))b|c)(d)", "(a)\\g<1>", "(?P<a>x)", "*(a)",
        "(a)(?-x:#)", "(?x)(a) #", "(?#a\\)(b)", "(?#a", "(a)???", "(a){1,2}+*", "[[a]](b)", "(?)(a)"
      ].each { |source| expect(statuses(source)).to eq(:unread), source }
    end

    it "agrees with CRuby on the extended patterns the walk reads" do
      expect(oracle("([[:alpha:]#]+)|(\\d+)", %w[ab 12], extended: true)).to eq(1 => :optional, 2 => :optional)
      expect(oracle("(a) # (b) a comment\n (c)? (d)", %w[ad acd], extended: true)).to eq(1 => :required,
                                                                                         2 => :optional, 3 => :required)
      expect(oracle("(a) ?b", %w[b ab], extended: true)).to eq(1 => :optional)
      expect(oracle("(?<x>a)\\ (?<y>[# ])? # (?<z>q)\n b", ["a  b", "a b", "a #b"], extended: true))
        .to eq(1 => :required, 2 => :optional, "x" => :required, "y" => :optional)
      expect(oracle("(foo)[[:space:]()]+(bar)?", ["foo ", "foo (bar"])).to eq(1 => :required, 2 => :optional)
    end

    it "reads nothing from the extended patterns whose comments or options it could misread" do
      expect(statuses("(?#a\\)(b)(c)", extended: true)).to eq(:unread)
      expect(statuses("(z)|(?u-x:#)", extended: true)).to eq(:unread)
      expect(statuses("(a) # c\n ?b", extended: true)).to eq(:unread)
      expect(statuses("(a)* ?b", extended: true)).to eq(:unread)
    end

    it "reads a raw vertical tab in an extended pattern as a literal, as Onigmo does" do
      expect(oracle("(a)\v?b", %W[ab a\vb], extended: true)).to eq(1 => :required)
    end

    it "agrees with CRuby on Redmine's LINKS_RE: a top-level alternation leaves every group optional" do
      read = oracle(links_re_source, ["see #12", " r5", "<a href='x'>y</a>", " project:foo"], extended: true)
      expect(read.values.uniq).to eq([:optional])
      expect(read.keys.grep(String)).to eq(Regexp.new(links_re_source, Regexp::EXTENDED).names)
    end
  end
end
