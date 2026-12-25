# frozen_string_literal: true

require "spec_helper"
require "open3"
require "rbconfig"
require_relative "../../tool/surface_write_census"

# ADR-137 WD2 — the verb table against the interpreter. The methods are listed by a child Ruby with RubyGems
# off, because what this process holds on `Module`, `Class` and `Kernel` depends on what it has required
# (`json` adds `Class#json_creatable?`, RubyGems adds `Kernel#gem`). The child's `RUBYOPT` and `RUBYLIB` are
# cleared for the same reason: a `-r` there loads a library into the listing.
RSpec.describe "tool/surface_write_census/verbs.rb" do
  let(:verbs) { SurfaceWriteCensus::Verbs }
  let(:listing) do
    <<~RUBY
      own = ->(mod) { (mod.instance_methods(false) + mod.private_instance_methods(false)).sort }
      puts "version " + RUBY_VERSION
      [Module, Class, Kernel, BasicObject, Binding].each { |mod| puts mod.name + " " + own.(mod).join(" ") }
      puts "main " + own.(singleton_class).join(" ")
    RUBY
  end

  let(:interpreter) { list_methods }

  def list_methods
    clean = { "RUBYOPT" => nil, "RUBYLIB" => nil }
    out, err, status = Open3.capture3(clean, RbConfig.ruby, "--disable=gems", "-e", listing, stdin_data: "")
    raise "the listing failed: #{err}" unless status.success?

    out.lines.to_h do |line|
      owner, *names = line.split
      [owner, names]
    end
  end

  def running = interpreter.fetch("version").first

  def methods_of(owner) = interpreter.fetch(owner).map(&:to_sym)

  it "was reviewed at the minor version of the Ruby that runs the suite" do
    expect(verbs::REVIEWED_AT).to include(running[/\A\d+\.\d+/]), <<~MESSAGE
      tool/surface_write_census/verbs.rb was reviewed at Ruby #{verbs::REVIEWED_AT.join(', ')} and the suite runs #{running}.
      Run this spec: each "classifies every method" failure names a method the new Ruby added or dropped.
      Give each a class in the table (and, for a write verb, count it in the census or list it in UNCOUNTED),
      record the version in ADDED_IN or REMOVED_IN, then add the new minor version to REVIEWED_AT.
    MESSAGE
  end

  %w[Module Class main Kernel BasicObject Binding].each do |owner|
    it "classifies every method #{owner} holds, and none it does not hold" do
      expect(verbs.names(owner, running)).to match_array(methods_of(owner))
    end
  end

  it "lists the same methods whatever `RUBYOPT` the suite runs under" do
    saved = ENV.fetch("RUBYOPT", nil)
    ENV["RUBYOPT"] = "-rjson"

    expect(list_methods).to eq(interpreter)
    expect(verbs.names("Kernel", running)).to match_array(list_methods.fetch("Kernel").map(&:to_sym))
  ensure
    ENV["RUBYOPT"] = saved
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
