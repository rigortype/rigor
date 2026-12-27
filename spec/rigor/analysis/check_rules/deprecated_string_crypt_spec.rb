# frozen_string_literal: true

require "spec_helper"
require "rigor/analysis/rule_catalog"

# Issue #4397 — `call.deprecated-string-crypt`: a call to `String#crypt`, which Ruby 4.1 deprecates and schedules for
# removal in Ruby 4.2 (Feature #22611), reported only when `.rigor.yml` states a 4.1+ runtime through an explicit
# `target_ruby`.
RSpec.describe "call.deprecated-string-crypt", type: :runner do
  def deprecations(source, target: "4.1", sig: {}, **config)
    config = config.transform_keys(&:to_s)
    config["target_ruby"] = target unless target.nil?
    analyze(source, sig: sig, config: config).diagnostics.select { |d| d.rule.to_s == "call.deprecated-string-crypt" }
  end

  def fired(source, **)
    deprecations(source, **).map(&:line)
  end

  let(:token_sig) do
    {
      "token.rbs" => <<~RBS
        class Token < String
        end

        class Object
          %a{rigor:v1:return: lowercase-string}
          def lower_token: () -> String
        end
      RBS
    }
  end

  let(:literal_call) { %("secret".crypt("ab")\n) }

  describe "the target_ruby gate" do
    it "is silent without a target_ruby key" do
      expect(fired(literal_call, target: nil)).to be_empty
    end

    it "is silent under a 4.1 nobody wrote: the value alone does not turn the rule on" do
      configuration = Rigor::Configuration.new({ "target_ruby" => "4.1" }, false, false)
      runner = Rigor::Analysis::Runner.new(configuration: configuration, cache_store: nil)
      result = guarded_run_source(runner, source: literal_call, path: "code.rb")
      expect(result.diagnostics.map { |d| d.rule.to_s }).not_to include("call.deprecated-string-crypt")
    end

    it "is silent under target_ruby 4.0" do
      expect(fired(literal_call, target: "4.0")).to be_empty
    end

    it "is silent under target_ruby latest, which names a parser rather than a runtime" do
      expect(fired(literal_call, target: "latest")).to be_empty
    end

    it "reports under an explicit target_ruby 4.1, naming the 4.2 removal version" do
      diagnostics = deprecations(literal_call)
      expect(diagnostics.map { |d| [d.line, d.column] }).to eq([[1, 10]])
      expect(diagnostics.first.message).to eq(
        "`String#crypt' is deprecated since Ruby 4.1 and will be removed in Ruby 4.2 (target_ruby: \"4.1\")"
      )
    end

    it "is a warning under balanced, info under lenient and an error under strict" do
      severities = %w[lenient balanced strict].map do |profile|
        deprecations(literal_call, severity_profile: profile).map(&:severity)
      end
      expect(severities).to eq([[:info], [:warning], [:error]])
    end
  end

  describe "the reported forms" do
    it "reports String#crypt on a String Constant, Nominal String, and RBS-known String subclass" do
      source = <<~RUBY
        class Token < String
        end

        "secret".crypt("ab")
        String.new("secret").crypt("ab")
        Token.new("secret").crypt("ab")
      RUBY
      expect(fired(source, sig: token_sig)).to eq([4, 5, 6])
    end

    it "reports String#crypt on a Refined String receiver" do
      source = <<~RUBY
        require "rigor/testing"
        include Rigor::Testing

        lower = lower_token
        assert_type("lowercase-string", lower)
        lower.crypt("ab")
      RUBY
      result = analyze(source, sig: token_sig, config: { "target_ruby" => "4.1" })
      expect(result.diagnostics.map(&:rule)).not_to include("assert.type-mismatch")
      expect(result.diagnostics.select { |d| d.rule == "call.deprecated-string-crypt" }.map(&:line)).to eq([6])
    end

    it "reports String#crypt on a Union whose every member is a String type" do
      source = <<~RUBY
        class Token < String
        end

        def pick(flag)
          a = flag ? "alpha" : "beta"
          a.crypt("ab")
          b = flag ? String.new("x") : Token.new("y")
          b.crypt("ab")
          c = flag ? "alpha" : lower_token
          c.crypt("ab")
        end
      RUBY
      expect(fired(source, sig: token_sig)).to eq([6, 8, 10])
    end

    it "reports implicit and explicit self calls inside a String or String-subclass instance context" do
      source = <<~RUBY
        class String
          def digest_base(salt)
            crypt(salt)
            self.crypt(salt)
            [1].each { crypt(salt) }
          end
        end

        class Token < String
          def digest_sub(salt)
            crypt(salt)
          end
        end
      RUBY
      expect(fired(source, sig: token_sig)).to eq([3, 4, 5, 11])
    end

    it "reports crypt through send, __send__ and public_send with a literal Symbol" do
      source = <<~RUBY
        class String
          def digest(salt)
            send(:crypt, salt)
            __send__(:crypt, salt)
            public_send(:crypt, salt)
          end
        end

        "secret".send(:crypt, "ab")
        "secret".__send__(:crypt, "ab")
        "secret".public_send(:crypt, "ab")
      RUBY
      expect(fired(source)).to eq([3, 4, 5, 9, 10, 11])
    end
  end

  describe "where it declines" do
    it "stays silent on String?, mixed Unions, Dynamic, non-String Constants, and unrelated classes" do
      source = <<~RUBY
        class Vault
          def encode(salt) = salt
        end

        module Scoped
          class String
            def encode(salt) = salt
          end
          String.new.crypt("ab")
        end

        def check(flag, untyped_value)
          maybe = flag ? "secret" : nil
          maybe.crypt("ab")
          mixed = flag ? "secret" : Vault.new
          mixed.crypt("ab")
          untyped_value.crypt("ab")
          Vault.new.crypt("ab")
          :secret.send(:crypt, "ab")
        end
        "secret".crypt("ab")
      RUBY
      expect(fired(source)).to eq([21])
    end

    it "stays silent on class-object contexts, singleton methods, top-level self, and instance_eval blocks" do
      source = <<~RUBY
        class Token < String
          crypt("ab")
          class << self
            crypt("ab")
          end
          def self.build = crypt("ab")
          def digest
            Object.new.instance_eval { crypt("ab") }
            Object.new.instance_exec { crypt("ab") }
          end
        end

        String.send(:crypt, "ab")
        "secret".instance_eval { crypt("ab") }
        "secret".instance_exec { crypt("ab") }
        crypt("ab")
      RUBY
      expect(fired(source, sig: token_sig)).to be_empty
    end

    it "does not match a String send target or enable public_send for ruby2_keywords" do
      source = <<~RUBY
        class A
          public_send(:ruby2_keywords, :a)
        end
        A.public_send(:ruby2_keywords, :a)
        Hash.public_send(:ruby2_keywords_hash?, {})
        "secret".send("crypt", "ab")
      RUBY
      all_rules = analyze(source, config: { "target_ruby" => "4.1" }).diagnostics.map(&:rule)
      expect(all_rules).not_to include("call.deprecated-string-crypt", "call.deprecated-ruby2-keywords")
    end

    it "is silenced by a project crypt method anywhere and records a defines:crypt dependency edge" do
      source = <<~RUBY
        class Vault
          def crypt(salt) = salt
        end

        "secret".crypt("ab")
      RUBY
      expect(fired(source)).to be_empty

      root = Prism.parse(%("secret".crypt("ab")\n)).value
      scope = Rigor::Scope.empty(environment: Rigor::Environment.new)
      index = Rigor::Inference::ScopeIndexer.index(root, default_scope: scope)
      recorded = Rigor::Analysis::DependencyRecorder.record_for("x.rb") do
        Rigor::Analysis::CheckRules::RubyDeprecations.diagnostics("x.rb", root, index, "4.1")
      end
      expect(recorded.missing).to include("defines:crypt")
    end

    it "reads RUBY_VERSION guards against the stated Ruby and declines undecided or jumping guards" do
      source = <<~RUBY
        "a".crypt("ab") if RUBY_VERSION < "4.1"
        "b".crypt("ab") if RUBY_VERSION >= "4.0"
        if RUBY_VERSION >= "4.1"
          nil
        else
          "c".crypt("ab")
        end
        unless Gem::Version.new(RUBY_VERSION) >= Gem::Version.new("4.1")
          "d".crypt("ab")
        end
        "e".crypt("ab") if RUBY_VERSION < "4.2"
        "f".crypt("ab") if RUBY_VERSION >= "4.0" && RUBY_ENGINE == "ruby"
        case RUBY_VERSION
        when "4.1.0" then "g".crypt("ab")
        end

        def guarded
          return if RUBY_VERSION >= "4.0"

          "h".crypt("ab")
        end
      RUBY
      expect(fired(source, target: "4.1")).to eq([2, 11])
    end
  end

  describe Rigor::Analysis::CheckRules::RubyDeprecations do
    def diagnostics_for(source, stated)
      root = Prism.parse(source).value
      scope = Rigor::Scope.empty(environment: Rigor::Environment.new)
      index = Rigor::Inference::ScopeIndexer.index(root, default_scope: scope)
      described_class.diagnostics("x.rb", root, index, stated)
    end

    it "says String#crypt was removed once the stated Ruby reaches 4.2 or later" do
      expect(diagnostics_for(literal_call, "4.2").map(&:message)).to eq(
        ["`String#crypt' was removed in Ruby 4.2 (target_ruby: \"4.2\")"]
      )
      expect(diagnostics_for(literal_call, "4.3").map(&:message)).to eq(
        ["`String#crypt' was removed in Ruby 4.2 (target_ruby: \"4.3\")"]
      )
    end

    it "treats a RUBY_VERSION < 4.2 guard arm as dead under a stated 4.2 runtime" do
      source = <<~RUBY
        "a".crypt("ab") if RUBY_VERSION < "4.2"
        "b".crypt("ab") if RUBY_VERSION >= "4.0"
      RUBY
      expect(diagnostics_for(source, "4.2").map(&:line)).to eq([2])
    end
  end

  describe "suppression and unused-suppression wiring" do
    it "treats a call.deprecated-string-crypt marker as inactive without a 4.1+ target_ruby" do
      source = %(1 + 2 # rigor:disable call.deprecated-string-crypt\n)
      default_rules = analyze(source).diagnostics.map(&:rule)
      expect(default_rules).not_to include("suppression.unused")

      active_rules = analyze(source, config: { "target_ruby" => "4.1" }).diagnostics.map(&:rule)
      expect(active_rules).to include("suppression.unused")
    end

    it "credits the marker when it suppresses a deprecated String#crypt call under target_ruby 4.1" do
      source = %("secret".crypt("ab") # rigor:disable call.deprecated-string-crypt\n)
      rules = analyze(source, config: { "target_ruby" => "4.1" }).diagnostics.map(&:rule)
      expect(rules).not_to include("call.deprecated-string-crypt", "suppression.unused")
    end
  end

  it "is listed in the rule catalogue with its documentation anchor" do
    entry = Rigor::Analysis::RuleCatalog::ENTRIES.fetch("call.deprecated-string-crypt")
    expect(entry.severity_by_profile).to eq(lenient: :info, balanced: :warning, strict: :error)
    expect(File.read(File.expand_path("../../../../docs/manual/04-diagnostics.md", __dir__)))
      .to include('<a id="rule-call-deprecated-string-crypt"></a>`call.deprecated-string-crypt`')
  end
end
