# frozen_string_literal: true

require "spec_helper"
require "tmpdir"

# Issue #4360 — a class comparison withholds the report of a `nil` only where the project neither assigns the constant
# nor gives `nil` another `==`. A warm `IncrementalSession` must agree with a cold run of the same tree while another
# file starts and stops doing so. Line 3 is reported throughout, so that no step compares two empty lists.
RSpec.describe "a class comparison and its `nil` — incremental" do
  def configuration(dir) = Rigor::Configuration.new("paths" => [File.join(dir, "app")])

  def reports(diagnostics)
    diagnostics.select { |row| row.rule == "call.possible-nil-receiver" }.map(&:line).sort
  end

  def full_run(dir)
    runner = Rigor::Analysis::Runner.new(configuration: configuration(dir), cache_store: nil)
    reports(guarded_run(runner, [File.join(dir, "app")]).diagnostics)
  end

  { "an assignment of the constant" => "String = nil unless defined?(String)\n",
    "a conditional assignment of the constant" => "String ||= nil\n",
    "an alias alone" => "class NilClass; alias == nil?; end\n",
    "an `==` for `nil`" => "class NilClass; def ==(other) = true; end\n",
    "an `==` in `Object`" => "class Object; def ==(other) = true; end\n",
    "an `==` evaluated into `NilClass`" => "NilClass.class_eval { def ==(other) = true }\n",
    "a defined `==`" => "NilClass.define_method(:==) { |other| true }\n",
    "a computed method name" => "NilClass.define_method(ENV['X']) { |other| true }\n",
    "a mixin into `NilClass`" => "module Eq; def ==(other) = true; end\nNilClass.prepend(Eq)\n" }.each do |form, source|
    it "agrees with a cold run as another file starts and stops holding #{form}" do
      Dir.mktmpdir do |dir|
        FileUtils.mkdir_p(File.join(dir, "app"))
        File.write(File.join(dir, "app", "use.rb"), <<~RUBY)
          k = rand > 0.5 ? String : nil
          k.new if k == String
          k.new
        RUBY
        other = File.join(dir, "app", "other.rb")
        File.write(other, "X = 1\n")
        session = Rigor::Analysis::IncrementalSession.new(configuration: configuration(dir),
                                                          paths: [File.join(dir, "app")])
        expect(reports(guarded_baseline(session))).to eq([3])
        [[source, [2, 3]], ["X = 1\n", [3]]].each do |text, rows|
          File.write(other, text)
          expect([reports(guarded_recheck(session).diagnostics), full_run(dir)]).to eq([rows] * 2)
        end
      end
    end
  end
end
