# frozen_string_literal: true

require "spec_helper"

# The `CheckRules` suppression system — `filter_suppressed` and the `suppression.*` surveillance rules that
# guard it. Three layers compose (project `disable:`, file-level `# rigor:disable-file`, line-level
# `# rigor:disable`), and every marker is recognised only when it OPENS the comment, so a directive quoted
# in ordinary prose is prose (issue #306; normative in type-specification/diagnostic-policy.md §
# "Marker position within a comment"). Every suppressing example is paired with the same fixture
# un-suppressed, so a decline can never pass vacuously.
RSpec.describe "diagnostic suppression", type: :runner do
  def rules_for(source, config: {})
    analyze(source, config: config).diagnostics.map(&:rule)
  end

  def suppression_rules(source)
    rules_for(source).select { |rule| rule&.start_with?("suppression.") }
  end

  # The one shape every example below suppresses or fails to suppress; asserted here so a later `be_empty`
  # can only mean "the suppression worked", never "the fixture stopped firing".
  def unsuppressed
    %("x".no_method\n)
  end

  it "fires on the bare fixture every other example suppresses" do
    expect(rules_for(unsuppressed)).to include("call.undefined-method")
  end

  describe "line-level `# rigor:disable`" do
    it "suppresses the named rule on the comment's own line" do
      expect(rules_for(%("x".no_method # rigor:disable call.undefined-method\n))).to be_empty
    end

    # `expand_token` legacy-alias arm: the unprefixed spelling must resolve to the canonical id.
    it "accepts the legacy unprefixed alias as a token" do
      expect(rules_for(%("x".no_method # rigor:disable undefined-method\n))).to be_empty
    end

    # `expand_token` family arm: `call` expands to every `call.*` id rather than matching literally.
    it "accepts a family wildcard token" do
      expect(rules_for(%("x".no_method # rigor:disable call\n))).to be_empty
    end

    it "accepts the `all` wildcard" do
      expect(rules_for(%("x".no_method # rigor:disable all\n))).to be_empty
    end

    it "binds only the line the comment sits on" do
      source = <<~RUBY
        "x".no_method # rigor:disable call.undefined-method
        "y".also_missing
      RUBY
      expect(rules_for(source)).to contain_exactly("call.undefined-method")
    end
  end

  describe "file-level `# rigor:disable-file`" do
    it "suppresses the named rule on every line" do
      source = <<~RUBY
        # rigor:disable-file call.undefined-method
        "x".no_method
        "y".also_missing
      RUBY
      expect(rules_for(source)).to be_empty
    end

    it "suppresses every rule under the `all` wildcard" do
      source = <<~RUBY
        # rigor:disable-file all
        "x".no_method
        [1].rotate(1, 2)
      RUBY
      expect(rules_for(source)).to be_empty
    end

    # Pairs with the previous example: without the marker the same two lines both fire, so the `be_empty`
    # above is the marker's doing.
    it "leaves both shapes firing without the marker" do
      source = <<~RUBY
        "x".no_method
        [1].rotate(1, 2)
      RUBY
      expect(rules_for(source)).to contain_exactly("call.undefined-method", "call.wrong-arity")
    end

    it "does not suppress rules it did not name" do
      source = <<~RUBY
        # rigor:disable-file call.wrong-arity
        "x".no_method
      RUBY
      # The idle marker is itself reported (issue #2545), which is not what this example is about.
      expect(rules_for(source) - ["suppression.unused"]).to contain_exactly("call.undefined-method")
    end
  end

  # `expand_rule_tokens` over the project's `.rigor.yml` `disable:` list — the branch of `filter_suppressed`
  # no in-source marker can reach.
  describe "project-level `disable:`" do
    it "drops a canonical id listed in the configuration" do
      expect(rules_for(unsuppressed, config: { "disable" => ["call.undefined-method"] })).to be_empty
    end

    it "drops a legacy unprefixed alias listed in the configuration" do
      expect(rules_for(unsuppressed, config: { "disable" => ["undefined-method"] })).to be_empty
    end

    it "drops a whole family listed in the configuration" do
      expect(rules_for(unsuppressed, config: { "disable" => ["call"] })).to be_empty
    end

    it "keeps a diagnostic whose rule the list does not name" do
      expect(rules_for(unsuppressed, config: { "disable" => ["flow"] })).to contain_exactly("call.undefined-method")
    end

    # Issue #1895 — `all` in the list is the same sentinel the file and line markers honour.
    it "drops every rule under `all`" do
      expect(rules_for(unsuppressed, config: { "disable" => ["all"] })).to be_empty
    end

    # The per-file filter on its own, without the run's final stamp (which applies the same list again).
    it "drops a rule-bearing row but keeps a rule-less one under `all` in `filter_suppressed`" do
      ruled = Rigor::Analysis::Diagnostic.new(path: "a.rb", line: 1, column: 1, message: "m",
                                              rule: "call.undefined-method")
      bare = Rigor::Analysis::Diagnostic.new(path: "a.rb", line: 1, column: 1, message: "parse")
      kept = Rigor::Analysis::CheckRules.filter_suppressed([ruled, bare], comments: [], disabled_rules: ["all"])
      expect(kept).to eq([bare])
    end
  end

  describe "marker surveillance" do
    it "warns that a typo'd token in a line marker resolves to nothing" do
      expect(suppression_rules(%("x".no_method # rigor:disable call.undefined-metod\n)))
        .to contain_exactly("suppression.unknown-rule")
    end

    it "warns on a typo'd token in a file marker" do
      expect(suppression_rules("# rigor:disable-file call.undefined-metod\n")).to contain_exactly(
        "suppression.unknown-rule"
      )
    end

    it "stays quiet when the token resolves" do
      expect(suppression_rules(%("x".no_method # rigor:disable call.undefined-method\n))).to be_empty
    end

    # `plugin.`-prefixed tokens are deliberately never flagged — plugin rule vocabularies load dynamically.
    it "never flags a `plugin.`-prefixed token" do
      expect(suppression_rules("x = 1 # rigor:disable plugin.anything.goes\n")).to be_empty
    end

    it "warns on a bare line marker that lists no rules" do
      expect(suppression_rules("x = 1 # rigor:disable\n")).to contain_exactly("suppression.empty")
    end

    it "warns on a bare file marker that lists no rules" do
      expect(suppression_rules("# rigor:disable-file\n")).to contain_exactly("suppression.empty")
    end

    it "warns on the RuboCop-reflex `disable-next-line` marker" do
      expect(suppression_rules(%("x".no_method # rigor:disable-next-line call.undefined-method\n)))
        .to contain_exactly("suppression.unknown-marker")
    end

    it "warns on a `rigor:enable` marker" do
      expect(suppression_rules("x = 1 # rigor:enable call\n")).to contain_exactly("suppression.unknown-marker")
    end

    # The surveillance rules flow through `filter_suppressed` like any other rule, and acknowledging one
    # never re-fires it (the token is known).
    it "is itself suppressible without regress" do
      source = %("x".no_method # rigor:disable call.undefined-metod, suppression.unknown-rule\n)
      expect(suppression_rules(source)).to be_empty
    end

    # Issue #321. The self-acknowledgement above is the INTENDED polarity — the surveillance rules are
    # ordinary tokens with no carve-out — but nothing pinned it over the whole diagnostic set, so a
    # refactor that reordered "compute surveillance diagnostics" against "apply suppression filtering"
    # could flip it with every example still green. The three below fix the polarity in place.
    #
    # They assert `rules_for`, not `suppression_rules`: the subset projection cannot tell "the
    # surveillance was acknowledged" apart from "the whole line got suppressed", and those are opposite
    # outcomes.
    it "lets a directive acknowledge the very warning it provokes" do
      source = "x = 1 # rigor:disable call.bogus-rule suppression.unknown-rule\n"
      expect(rules_for(source)).to be_empty
    end

    # The control for the example above: without the acknowledging token the same directive warns, so the
    # silence there is the self-ack and not a fixture that stopped firing.
    it "warns on the same directive when the acknowledgement is absent" do
      expect(rules_for("x = 1 # rigor:disable call.bogus-rule\n")).to contain_exactly("suppression.unknown-rule")
    end

    # The other half of the polarity: acknowledging the surveillance must not lend the bogus token any
    # suppressing power it did not have. The diagnostic the typo failed to name still fires.
    it "leaves the diagnostic the unknown token failed to name" do
      source = %("x".no_method # rigor:disable call.bogus-rule suppression.unknown-rule\n)
      expect(rules_for(source)).to contain_exactly("call.undefined-method")
    end
  end

  # Issue #2545 — `suppression.unused`. Each report is paired with the used marker beside it, so a silence can
  # only mean the marker was credited.
  describe "`suppression.unused`" do
    def unused_rows(source, config: {})
      analyze(source, config: config).diagnostics.select { |d| d.rule == "suppression.unused" }
    end

    it "reports an own-line marker over a line that fires, since a marker binds its own line" do
      rows = unused_rows(<<~RUBY)
        # rigor:disable call.undefined-method
        "x".no_method
      RUBY
      expect(rows.map(&:line)).to eq([1])
      expect(rows.first.severity).to eq(:info)
      expect(rows.first.message).to include("`call.undefined-method`")
    end

    it "reports a marker whose rule is silent on its line and not one whose rule fired" do
      expect(unused_rows(%(1 + 2 # rigor:disable call.undefined-method\n)).size).to eq(1)
      expect(unused_rows(%("x".no_method # rigor:disable call.undefined-method\n))).to be_empty
    end

    it "reports only the idle rule of a marker whose other rule suppressed something" do
      rows = unused_rows(%("x".no_method # rigor:disable call.undefined-method, call.wrong-arity\n))
      expect(rows.map(&:column)).to eq([54])
      expect(rows.first.message).to include("`call.wrong-arity`")
    end

    it "credits both a file marker and the line marker that repeats it" do
      source = <<~RUBY
        # rigor:disable-file call.undefined-method
        "x".no_method # rigor:disable call.undefined-method
      RUBY
      expect(unused_rows(source)).to be_empty
      expect(unused_rows(source.sub('"x".no_method', "1 + 2")).map(&:line)).to contain_exactly(1, 2)
    end

    it "credits a marker whose diagnostic a dead version-guard arm dropped" do
      source = <<~RUBY
        # rigor:disable-file call.undefined-method
        if RUBY_VERSION < "2.0"
          "x".no_method
        end
      RUBY
      expect(unused_rows(source)).to be_empty
      expect(unused_rows(source.sub('"x".no_method', "1 + 2")).map(&:line)).to eq([1])
    end

    it "does not report an idle marker inside a dead version-guard arm, as in a live one" do
      dead = <<~RUBY
        if RUBY_VERSION < "2.0"
          1 + 2 # rigor:disable call.undefined-method
        end
      RUBY
      expect(unused_rows(dead)).to be_empty
      expect(unused_rows(dead.sub("RUBY_VERSION < ", "RUBY_VERSION >= ")).map(&:line)).to eq([2])
    end

    it "stays silent for a rule `disable:` or the severity profile turns off" do
      source = %(1 + 2 # rigor:disable call.wrong-arity\n)
      expect(unused_rows(source).size).to eq(1)
      expect(unused_rows(source, config: { "disable" => ["call.wrong-arity"] })).to be_empty
      expect(unused_rows(source, config: { "severity_overrides" => { "call.wrong-arity" => "off" } })).to be_empty
    end

    it "stays silent for the deprecation rule unless the stated Ruby runs it" do
      source = %(1 + 2 # rigor:disable call.deprecated-ruby2-keywords\n)
      expect(unused_rows(source)).to be_empty
      expect(unused_rows(source, config: { "target_ruby" => "4.1" }).size).to eq(1)
    end

    # The deprecation rows join after the dead-arm filter, so they are credited separately from the other rows.
    it "credits a marker with the deprecation row it suppressed" do
      source = <<~RUBY
        def m(*args) = args
        ruby2_keywords :m # rigor:disable call.deprecated-ruby2-keywords
      RUBY
      config = { "target_ruby" => "4.1" }
      expect(unused_rows(source, config: config)).to be_empty
      expect(rules_for(source.sub(" # rigor:disable call.deprecated-ruby2-keywords", ""), config: config))
        .to include("call.deprecated-ruby2-keywords")
    end

    it "is a warning under the strict profile and can be turned off" do
      source = %(1 + 2 # rigor:disable call.wrong-arity\n)
      expect(unused_rows(source, config: { "severity_profile" => "strict" }).map(&:severity)).to eq([:warning])
      expect(unused_rows(source, config: { "severity_overrides" => { "suppression.unused" => "off" } })).to be_empty
    end

    it "does not double-report a token `suppression.unknown-rule` already flags" do
      expect(rules_for(%(1 + 2 # rigor:disable call.undefined-metod\n))).to eq(["suppression.unknown-rule"])
    end
  end

  # Issue #306 — the anchoring. Each decline is paired with the genuinely-anchored sibling that still works,
  # so "nothing happened" can never be the fixture rather than the rule.
  describe "marker position within the comment" do
    it "ignores a file marker quoted inside prose" do
      source = <<~RUBY
        # Suppress the whole file with `# rigor:disable-file all` near the top.
        "x".no_method
      RUBY
      expect(rules_for(source)).to contain_exactly("call.undefined-method")
    end

    it "still honours the same file marker written at the start of its comment" do
      source = <<~RUBY
        # rigor:disable-file all
        "x".no_method
      RUBY
      expect(rules_for(source)).to be_empty
    end

    it "ignores a line marker quoted inside prose" do
      expect(rules_for(%("x".no_method # see `# rigor:disable call.undefined-method`\n)))
        .to contain_exactly("call.undefined-method")
    end

    it "warns about nothing when a typo'd marker is merely quoted" do
      source = <<~RUBY
        # A typo like `# rigor:disable call.undefined-metod` suppresses nothing.
        x = 1
      RUBY
      expect(rules_for(source)).to be_empty
    end

    # The anchored sibling of the previous example: the same token, this time actually a directive.
    it "warns when that typo'd marker opens its comment" do
      expect(suppression_rules("# rigor:disable call.undefined-metod\nx = 1\n"))
        .to contain_exactly("suppression.unknown-rule")
    end

    it "ignores an unknown marker quoted inside prose" do
      source = <<~RUBY
        # Rigor has no `# rigor:disable-next-line <rule>` form.
        x = 1
      RUBY
      expect(rules_for(source)).to be_empty
    end

    # A doc-tool `##` comment is not a directive: the second `#` is neither whitespace nor the marker word.
    it "ignores a doubled `##` marker" do
      source = <<~RUBY
        ## rigor:disable-file all
        "x".no_method
      RUBY
      expect(rules_for(source)).to contain_exactly("call.undefined-method")
    end

    # An `=begin`/`=end` comment token starts at `=begin`, so the anchor can never match inside one.
    it "ignores a marker inside an `=begin` block comment" do
      source = <<~RUBY
        =begin
        # rigor:disable-file all
        =end
        "x".no_method
      RUBY
      expect(rules_for(source)).to contain_exactly("call.undefined-method")
    end

    # The anchor constrains position, not spacing: `#` immediately followed by the marker word still works.
    it "accepts a marker with no space after the `#`" do
      expect(rules_for(%("x".no_method #rigor:disable call.undefined-method\n))).to be_empty
    end

    it "accepts a marker indented on its own line" do
      source = <<~RUBY
        def wrapper
          # rigor:disable-file call.undefined-method
          "x".no_method
        end
      RUBY
      expect(rules_for(source)).to be_empty
    end
  end

  # Ruby does not validate a comment or the data after `__END__`, so a byte that is invalid in UTF-8 (a latin-1
  # `caf\xE9`, a binary blob) reaches the suppression-marker regexps raw. `analyze` raises on the internal
  # analyzer error that used to produce, and the diagnostic below proves the file was still analysed (#1818).
  describe "a file holding a byte that is invalid in UTF-8" do
    it "analyses a file with the byte in a comment" do
      source = "# caf\xFF\nclass A\n  def go(a) = a\nend\nA.new.go(1, 2)\n"

      expect(source).not_to be_valid_encoding
      expect(analyze(source).diagnostics.map(&:rule)).to include("call.wrong-arity")
    end

    it "still honours a suppression comment above binary `__END__` data" do
      source = "\"x\".no_method # rigor:disable call.undefined-method\n\"y\".no_method\n\n__END__\n\xFF\xFE binary\n"

      expect(source).not_to be_valid_encoding
      diagnostics = analyze(source).diagnostics.select { |d| d.rule == "call.undefined-method" }
      expect(diagnostics.map(&:line)).to eq([2])
    end

    # The parse-failure path runs `ErbTemplateDetector` over the raw source, which must not raise either.
    it "reports the parse error, not an internal error, when the file also fails to parse" do
      source = "# caf\xFF\ndef (\n"

      expect(analyze(source).diagnostics.map(&:message)).to include(a_string_matching(/expected/))
    end

    it "reports the parse error for an invalid byte inside a string literal" do
      source = "s = \"caf\xFF\"\n"

      expect(analyze(source).diagnostics.map(&:message)).to include(a_string_matching(/invalid multibyte/))
    end

    it "reads the marker out of a comment that itself holds the byte" do
      source = "\"x\".no_method # rigor:disable call.undefined-method caf\xFF\n"

      expect(analyze(source).diagnostics.map(&:rule)).not_to include("call.undefined-method")
    end
  end

  # `filter_suppressed` refuses to drop a `rule == nil` diagnostic: a parse failure is not something an
  # author may silence away, so even the broadest marker leaves it standing.
  it "never suppresses a rule-less diagnostic" do
    source = <<~RUBY
      # rigor:disable-file all
      def broken(
    RUBY
    expect(analyze(source).diagnostics.map(&:rule)).to include(nil)
  end
end
