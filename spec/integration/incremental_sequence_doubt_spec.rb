# frozen_string_literal: true

# Issue #4145 — the mark on a statement list (`Scope#sequence_doubts`) is set when the list is typed, from a type that
# may rest on another file. An incremental run must set it anew when that file changes.
require "spec_helper"
require "tmpdir"

require "rigor/analysis/incremental_session"

RSpec.describe "the mark on a statement list in an incremental run (#4145)", type: :runner do
  let(:caller_source) do
    <<~RUBY
      class Page
        def run(pick)
          c = nil
          d = [(c = 5; Pick.go(c))].last
          d.zork
        end
      end
    RUBY
  end

  def configuration(dir) = Rigor::Configuration.new("paths" => [dir])

  def reports(diagnostics) = diagnostics.map(&:rule).grep("call.undefined-method")

  def write_rule(dir, answer) = File.write(File.join(dir, "rule.rb"), "class Rule\n  def answer = #{answer}\nend\n")

  it "goes and comes with the type another file gives the list" do
    environment = Rigor::Environment.for_project
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "page.rb"), caller_source)
      File.write(File.join(dir, "pick.rb"), "class Pick\n  def self.go(_value) = Rule.new.answer\nend\n")
      write_rule(dir, "nil")
      session = Rigor::Analysis::IncrementalSession.new(configuration: configuration(dir), environment: environment)
      found = [reports(guarded_baseline(session))]
      cold = []
      %w[1 nil].each do |answer|
        write_rule(dir, answer)
        found << reports(guarded_recheck(session).diagnostics)
        runner = Rigor::Analysis::Runner.new(configuration: configuration(dir), cache_store: nil,
                                             environment: environment)
        cold << reports(guarded_run(runner).diagnostics)
      end
      expect(found).to eq([[], ["call.undefined-method"], []])
      expect(cold).to eq(found.drop(1))
    end
  end
end
