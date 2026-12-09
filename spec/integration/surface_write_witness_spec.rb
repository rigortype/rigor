# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "tmpdir"

require "rigor/analysis/runner"
require "rigor/configuration"
require_relative "../support/ruby_run"
require_relative "../support/surface_write_witness_fixtures"
require_relative "../../tool/surface_write_census"

# ADR-137 (#3774 slice S0) — the witness of the surface-write model, over the programs under
# `spec/integration/fixtures/surface_write_witness/`. Each fixture is a correct program; its
# header states where its writes sit in the census, which named assumption it breaks, what Ruby prints, whether
# `ruby -w` reports a redefinition, and what `rigor check` reports on it today. This spec holds each tag to the
# thing it describes. It changes no answer: the wrong ones are pinned as they are.
RSpec.describe "surface-write witness (ADR-137)", type: :runner do
  let(:fixtures) { SurfaceWriteWitnessFixtures.all }
  let(:consult) { SurfaceWriteWitnessFixtures.consult }

  def ruby_under_w(fixture)
    Dir.mktmpdir("rigor-surface-write-") do |dir|
      path = File.join(dir, "fixture.rb")
      File.write(path, fixture.source)
      args = ["-w"]
      if fixture.prelude
        File.write(File.join(dir, "prelude.rb"), fixture.prelude)
        args += ["-r", File.join(dir, "prelude.rb")]
      end
      out, err, status = RubyRun.capture(*args, path)
      raise "Ruby failed on #{fixture.id}: #{err}" unless status.success?

      redefined = err.lines.grep(/method redefined/).map { |line| line[/discarding old (\S+)/, 1] }.uniq
      [out.strip, redefined.empty? ? "none" : "method redefined (#{redefined.join(', ')})"]
    end
  end

  def answers(fixture)
    Dir.mktmpdir("rigor-surface-write-") do |dir|
      Dir.chdir(dir) do
        FileUtils.mkdir_p("lib")
        File.write("lib/a.rb", fixture.source)
        configuration = Rigor::Configuration.new(Rigor::Configuration::DEFAULTS.merge("paths" => %w[lib],
                                                                                      "workers" => 0))
        runner = Rigor::Analysis::Runner.new(configuration: configuration, cache_store: nil)
        guarded_run(runner, %w[lib]).diagnostics.map do |diagnostic|
          polarity = diagnostic.message[/always (falsey|truthy)/, 1]
          "#{diagnostic.qualified_rule}@#{diagnostic.line}#{":#{polarity}" if polarity}"
        end.sort
      end
    end
  end

  it "holds the consult's 85 programs and a witness of every named assumption" do
    expect(consult.size).to eq(85)
    expect(fixtures.map(&:assumption).uniq - ["none"]).to match_array(SurfaceWriteWitnessFixtures::ASSUMPTIONS)
  end

  it "has `ruby -w` report a redefinition on the NR witnesses that plainly overwrite, and on no other" do
    silent = fixtures.select { |fixture| fixture.assumption == "NR" && fixture.tags.fetch("ruby -w") == "none" }

    expect(silent.map(&:name)).to contain_exactly("x04_nr_alias_chain_no_warning", "x05_nr_computed_remove_method")
  end

  SurfaceWriteWitnessFixtures.all.each do |fixture|
    describe fixture.id do
      it "states every tag" do
        expect(fixture.tags.keys).to include(*SurfaceWriteWitnessFixtures::REQUIRED_TAGS)
        expect(fixture.tags.keys - SurfaceWriteWitnessFixtures::REQUIRED_TAGS - %w[prelude note]).to be_empty
      end

      it "sits in the census cells its header states (#{fixture.tags['cell']})" do
        rows = SurfaceWriteCensus.of_sources("a.rb" => fixture.source).rows

        expect(rows.map(&:cell).uniq.sort).to eq(fixture.cells)
      end

      it "prints `#{fixture.tags['ruby']}` under `ruby -w`, which reports #{fixture.tags['ruby -w']}" do
        expect(ruby_under_w(fixture)).to eq([fixture.tags.fetch("ruby"), fixture.tags.fetch("ruby -w")])
      end
    end
  end

  # Today's answers, wrong ones included. Flip the `today:` tag of a fixture when the slice of #3774 that
  # changes its answer lands, and the count below with it.
  describe "what `rigor check` answers today" do
    SurfaceWriteWitnessFixtures.all.each do |fixture|
      it "#{fixture.id}: #{fixture.tags['today']}" do
        expect(answers(fixture)).to eq(fixture.today)
      end
    end

    it "is wrong on 54 of the consult's 85 programs" do
      expect(consult.count(&:wrong_today?)).to eq(54)
    end
  end
end
