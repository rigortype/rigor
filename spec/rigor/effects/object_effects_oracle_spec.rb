# frozen_string_literal: true

require "spec_helper"
require_relative "../../support/object_effects_oracle"

# ADR-135 WD4: the object-effects table (`data/effects/object_effects.yml`) against the interpreter. Every row whose
# class the oracle has samples for is called under Ruby (`spec/support/object_effects_oracle.rb`), and five oracles look
# for a sample that refutes it. An oracle refutes a row; none proves one, so a "reads", "fresh", "borrowed" or
# "immediate" claim names the samples that failed to refute it, and this spec checks they ran.
RSpec.describe "the object-effects table against the interpreter (ADR-135 WD4)" do
  def self.vocabulary
    {
      "receiver" => %w[reads adds removes reorders rewrites replaces reconfigures],
      "removes" => %w[nil argument argument_elements block_truthy block_falsey position splice all duplicates nested],
      "parts" => %w[elements keys values],
      "empties" => [true, false],
      "result" => %w[value fresh fresh_parts part self self_block block holds_self arg0 arg1 arg2],
      "arguments" => %w[kept kept_by_result parts_kept borrowed],
      "block" => %w[immediate deferred],
      "yields" => %w[parts fresh_parts self memo_first memo_last arguments],
      "block_value" => ["discarded"],
      "rebinds_self" => [true],
      "part_arity" => %w[0 1 1.. 1..2],
      "samples" => Rigor::Effects::ObjectEffects::TABLE.samples.keys,
      "why" => nil
    }
  end

  def table = Rigor::Effects::ObjectEffects::TABLE

  def vocabulary = self.class.vocabulary

  def every_row = table.rows.values.flat_map { |owners| owners.values.flat_map(&:values) }

  def sampled = every_row.select { |row| row.side == :instance && ObjectEffectsOracle.sampled_classes(row.owner).any? }

  def self.label(row) = "#{row.owner}#{row.side == :singleton ? '.' : '#'}#{row.selector}"

  def observed(row) = ObjectEffectsOracle.observe(row.owner, row.selector)

  # The rows `refuted` answers a reason for, as `"Owner#selector: reason"`.
  def refuted(rows)
    rows.filter_map do |row|
      reason = yield(row, observed(row))
      "#{self.class.label(row)}: #{reason}" if reason
    end
  end

  describe "the schema" do
    it "spells every facet and every value from the table's vocabulary" do
      wrong = every_row.flat_map do |row|
        row.facets.flat_map do |facet, _|
          next ["#{self.class.label(row)}: facet #{facet}"] unless vocabulary.key?(facet)
          next [] if vocabulary[facet].nil?

          (row.values(facet) - vocabulary[facet]).map { |value| "#{self.class.label(row)}: #{facet} #{value.inspect}" }
        end
      end
      expect(wrong).to eq([])
    end

    it "names the samples of every reads, fresh, borrowed or immediate claim, and a hand sample's witness" do
      unnamed = every_row.filter_map do |row|
        claims = row.values("receiver") == ["reads"] || row.values("result").include?("fresh") ||
                 row.values("arguments").include?("borrowed") || row.values("block").include?("immediate")
        next unless claims

        samples = row.values("samples")
        next "#{self.class.label(row)}: no samples" if samples.empty?

        "#{self.class.label(row)}: a hand sample with no why" if samples.include?("hand") && !row.facets.key?("why")
      end
      expect(unnamed).to eq([])
    end

    it "names only samples the oracle draws for a row it samples itself" do
      expect(every_row.select { |row| row.values("samples").include?("oracle") } - sampled).to eq([])
    end

    # Through its ancestry a method Enumerator::Lazy redefines would read the eager row it replaces (#3752), so every
    # method it defines itself has its own row, and no row names one it does not define, on any supported Ruby.
    it "rows every method Enumerator::Lazy defines itself, and no other" do
      rowed = table.rows.fetch(:instance).fetch("Enumerator::Lazy").keys.map(&:to_sym)
      own = Enumerator::Lazy.public_instance_methods(false)
      newer = Gem::Version.new(RUBY_VERSION) < Gem::Version.new("4.1") ? %i[tap_each] : []
      expect([own - rowed, rowed - own]).to eq([[], newer])
    end
  end

  describe "the oracles" do
    it "finds no row the oracle samples that no sample could call" do
      vacuous = refuted(sampled.select { |row| row.values("samples").include?("oracle") }) do |row, seen|
        next "never called" if seen.exercised.zero?

        "its block never ran" if row.values("block").include?("immediate") && seen.block_ran.zero?
      end
      expect(vacuous).to eq([])
    end

    it "finds no reads row that raised FrozenError on a frozen receiver (frozen receiver)" do
      expect(refuted(sampled) do |row, seen|
        "raised FrozenError" if row.values("receiver") == ["reads"] && seen.frozen_raise
      end)
        .to eq([])
    end

    it "finds no row that omits an identity some sample answered (result identity)" do
      wrong = refuted(sampled.reject { |row| row.values("result").empty? }) do |row, seen|
        claimed = row.values("result")
        answered = seen.results.map(&:to_s) + seen.argument_results.map { |index| "arg#{index}" }
        answered += %w[part fresh fresh_parts value].select { |kind| seen[kind.to_sym] }
        answered.delete("self_block") if claimed.include?("self")
        missing = answered - claimed
        "answered #{missing.join(', ')}" unless missing.empty?
      end
      expect(wrong).to eq([])
    end

    it "finds no row that omits holds_self of a result the receiver was reachable from (reachability)" do
      wrong = refuted(sampled.reject { |row| row.values("result").empty? }) do |row, seen|
        "the result held the receiver" if seen.holds_self && !row.values("result").include?("holds_self")
      end
      expect(wrong).to eq([])
    end

    it "finds no row that says borrowed of an argument a sample kept, or states arguments without it (retention)" do
      wrong = refuted(sampled.reject { |row| row.values("arguments").empty? }) do |row, seen|
        claimed = row.values("arguments")
        if claimed.include?("borrowed") && (seen.kept_arguments || seen.result_kept_arguments)
          "kept a borrowed argument"
        elsif seen.kept_arguments && !claimed.include?("kept")
          "the receiver kept an argument"
        elsif seen.result_kept_arguments && !claimed.intersect?(%w[kept kept_by_result])
          "the result kept an argument"
        end
      end
      expect(wrong).to eq([])
    end

    it "finds no immediate block run only once its result was consumed, nor a rebound self left unsaid (block)" do
      wrong = refuted(sampled) do |row, seen|
        if row.values("block").include?("immediate") && seen.block_deferred
          "the block ran after the call returned"
        elsif seen.block_self && !row.facets["rebinds_self"]
          "the block ran with the receiver as self"
        end
      end
      expect(wrong).to eq([])
    end

    it "finds no row that cannot empty a receiver a sample emptied, nor discards a block value a sample read" do
      wrong = refuted(sampled) do |row, seen|
        if row.facets["empties"] == false && seen.emptied
          "emptied a non-empty receiver"
        elsif row.values("block_value").include?("discarded") && seen.block_value_used
          "a truthy and a falsy block left different results"
        end
      end
      expect(wrong).to eq([])
    end
  end

  describe "the projections" do
    # Each sub-query of a projection, its `groups:` or `sources:` merged over it, and a group's own `sources:` over
    # the group.
    def self.queries(spec)
      base = spec.except("groups", "sources")
      parts = spec["groups"]&.values || spec["sources"] || [{}]
      parts.flat_map do |part|
        Array(part["sources"] || [{}]).map { |source| base.merge(part.except("sources")).merge(source) }
      end
    end

    def holds?(query, klass, selector)
      side = query["side"].is_a?(Hash) ? query["side"].fetch(klass) : query.fetch("side", "instance")
      row = Rigor::Effects::ObjectEffects::TABLE.row(klass, selector, side: side.to_sym)
      !row.nil? && (!query["own"] || row.owner == klass) && Rigor::Effects::ObjectEffects.satisfies?(row, query)
    end

    def curated_pairs(query)
      names = query.fetch("names")
      return names.flat_map { |klass, list| list.map { |name| [name, [klass]] } } if names.is_a?(Hash)

      names.map { |name| [name, Array(query.fetch("of"))] }
    end

    Rigor::Effects::ObjectEffects::TABLE.projections.each do |name, spec|
      describe name do
        let(:queries) { self.class.queries(spec) }

        if spec.key?("names")
          it "holds each of its names to its query, but the violations it lists" do
            failing = queries.flat_map do |query|
              curated_pairs(query).reject do |n, classes|
                classes.any? { |klass| holds?(query, klass, n) }
              end
            end
            failing = failing.map(&:first).uniq
            expect(failing - spec.fetch("violations", {}).keys).to eq([])
          end

          it "lists no violation its query holds for, and gives each a reason" do
            violations = spec.fetch("violations", {})
            held = violations.keys.select do |n|
              queries.any? do |query|
                curated_pairs(query).any? do |pair, classes|
                  pair == n && classes.any? { |klass| holds?(query, klass, n) }
                end
              end
            end
            expect(held).to eq([])
            expect(violations.values).to all(be_a(String).and(satisfy { !it.empty? }))
          end
        else
          it "lists only except: rows its query answers and plus: rows it does not, each with a reason" do
            stale = queries.flat_map do |query|
              matched = ->(n) { Array(query.fetch("of")).any? { |klass| holds?(query, klass, n) } }
              query.fetch("except", {}).keys.reject(&matched).map { "except #{it}" } +
                query.fetch("plus", {}).keys.select(&matched).map { "plus #{it}" }
            end
            expect(stale).to eq([])
            reasons = queries.flat_map { |query| query.fetch("except", {}).values + query.fetch("plus", {}).values }
            expect(reasons).to all(be_a(String).and(satisfy { !it.empty? }))
          end
        end
      end
    end
  end

  # ADR-135 WD3: a generated method takes a rule, not an empty row.
  describe "the generated-method rules" do
    def rule(kind) = Rigor::Effects::ObjectEffects.generated(kind)

    let(:holder) do
      Class.new do
        attr_accessor :slot
      end
    end

    it "reads an attribute reader's slot as a part, and refuses no frozen receiver" do
      part = +"held"
      object = holder.new.tap { it.slot = part }
      expect(object.freeze.slot).to equal(part)
      expect(rule(:attr_reader).values_at("receiver", "result")).to eq([["reads"], ["part"]])
    end

    it "reads an attribute writer as keeping its argument, which it answers" do
      argument = +"kept"
      object = holder.new
      expect(object.public_send(:slot=, argument)).to equal(argument)
      expect(object.slot).to equal(argument)
      expect { holder.new.freeze.slot = argument }.to raise_error(FrozenError)
      expect(rule(:attr_writer).values_at("receiver", "result", "arguments")).to eq([["rewrites"], ["arg0"], ["kept"]])
    end

    it "reads a Struct or Data member reader as a part, and a Struct member writer as keeping its argument" do
      member = +"member"
      expect(Struct.new(:m).new(member).freeze.m).to equal(member)
      expect(Data.define(:m).new(m: member).m).to equal(member)
      expect(rule(:struct_member_reader)["result"]).to eq(["part"])
      struct = Struct.new(:m).new
      struct.m = member
      expect(struct.m).to equal(member)
      expect(rule(:struct_member_writer)["arguments"]).to eq(["kept"])
    end

    it "gives a delegator its target's row" do
      expect(rule(:delegator)["target"]).to eq("row")
    end
  end

  # WD4: a public method of the four classes with no row is printed, so a new Ruby's additions surface.
  it "prints the public methods of Array, Hash, Set and String that have no row" do
    uncatalogued = %w[Array Hash Set String].to_h do |name|
      klass = Object.const_get(name)
      names = klass.public_instance_methods.select do |method|
        location = klass.instance_method(method).source_location
        (location.nil? || location.first.start_with?("<internal:")) && table.row(name, method).nil?
      end
      [name, names.sort]
    end
    listed = uncatalogued.map { |name, names| "#{name} (#{names.size}): #{names.join(' ')}" }.join("; ")
    RSpec.configuration.reporter.message("Object-effects table: methods with no row, #{listed}")
    expect(uncatalogued.values.map(&:size)).to all(be_positive)
  end
end
