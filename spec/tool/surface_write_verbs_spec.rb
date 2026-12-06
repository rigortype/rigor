# frozen_string_literal: true

require "spec_helper"
require_relative "../support/ruby_run"
require_relative "../../tool/surface_write_census"

# ADR-137 WD2 — the verb table against the interpreter. The methods are listed by a child Ruby with RubyGems
# off, because what this process holds on `Module` and `Class` depends on what it has required (`json` adds
# `Class#json_creatable?`).
RSpec.describe "tool/surface_write_census/verbs.rb" do
  let(:verbs) { SurfaceWriteCensus::Verbs }
  let(:listing) do
    <<~RUBY
      own = ->(mod) { (mod.instance_methods(false) + mod.private_instance_methods(false)).sort }
      puts "version " + RUBY_VERSION
      { "Module" => Module, "Class" => Class, "Kernel" => Kernel, "BasicObject" => BasicObject }.each do |name, mod|
        puts name + " " + own.(mod).join(" ")
      end
      puts "main " + own.(singleton_class).join(" ")
    RUBY
  end

  let(:interpreter) do
    out, err, status = RubyRun.capture("--disable=gems", "-e", listing)
    raise "the listing failed: #{err}" unless status.success?

    out.lines.to_h do |line|
      owner, *names = line.split
      [owner, names]
    end
  end

  def methods_of(owner) = interpreter.fetch(owner).map(&:to_sym)

  it "was reviewed at the minor version of the Ruby that runs the suite" do
    expect(interpreter.fetch("version").first).to start_with("#{verbs::REVIEWED_AT}.")
  end

  %w[Module Class main].each do |owner|
    it "classifies every method #{owner} holds, and none it does not hold" do
      expect(verbs.names(owner)).to match_array(methods_of(owner))
    end
  end

  %w[Kernel BasicObject].each do |owner|
    it "names only methods #{owner} holds" do
      expect(verbs.names(owner) - methods_of(owner)).to be_empty
    end
  end

  it "puts each name in one class of the closed list" do
    verbs::TABLES.each do |owner, table|
      expect(table.keys - verbs::CLASSES).to be_empty, "#{owner} uses a class outside the list"
      expect(table.values.flatten.tally.select { |_name, count| count > 1 }).to be_empty
    end
  end

  it "has the census count every write verb, or say why it does not" do
    writing = verbs.write_verbs
    counted = SurfaceWriteCensus::COUNTED

    expect(counted - writing).to be_empty
    expect(writing - counted).to match_array(verbs::UNCOUNTED.keys)
  end

  it "classes the census's computed-call spellings as carriers and its hooks as hooks" do
    classes = verbs::TABLES.values.each_with_object({}) do |table, found|
      table.each { |klass, names| names.each { |name| (found[name] ||= []) << klass } }
    end

    expect(SurfaceWriteCensus::SEND.map { |name| classes[name] }).to all(eq([:carrier]))
    expect(SurfaceWriteCensus::HOOKS.map { |name| classes[name] }).to all(eq([:hook]))
  end
end
