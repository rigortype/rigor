# frozen_string_literal: true

require "fileutils"
require "tmpdir"
require_relative "ruby_run"
require_relative "definition_position_witness"

# The typed lane's witness (#143 S4, issue #3564): a fixture is a small project and one call in it, asked through
# `LanguageServer::DefinitionProvider` with the cursor on the call's name, beside the methods a child Ruby enters
# from that call while it runs the fixture's `drive` expression under a `TracePoint`.
module DefinitionTypedWitness
  # `files` is the project, `{name => source}`; the call is the `nth` occurrence of `needle` in the first file (the
  # last by default), the cursor `offset` bytes into it. `drive` is the Ruby expression that runs the call. `expect`
  # is `:holds` (the answer holds every location Ruby enters from the call) or the refusal reason. `prelude` is Ruby
  # the child loads first and Rigor never sees. `paths` are the configuration's `paths:` (all of the project by
  # default); the child loads every file, in order.
  Fixture = Data.define(:id, :files, :needle, :nth, :offset, :drive, :expect, :prelude, :paths)

  module_function

  # A fixture of one file, `a.rb`; `options` are `nth`, `offset` and `prelude`.
  def fixture(id, needle, drive, expect, source, **)
    Fixture.new(id: id, files: { "a.rb" => source }, needle: needle, drive: drive, expect: expect, nth: -1,
                offset: 0, prelude: nil, paths: ["."], **)
  end

  # A fixture of several files; the call is in the first.
  def project(id, needle, drive, expect, files, **)
    Fixture.new(id: id, files: files, needle: needle, drive: drive, expect: expect, nth: -1, offset: 0, prelude: nil,
                paths: ["."], **)
  end

  # What the provider answers: `["a.rb:line", ...]` or the refusal reason.
  def answer(fixture)
    DefinitionPositionWitness.ask(fixture.files, fixture.needle, nth: fixture.nth, offset: fixture.offset,
                                                                 paths: fixture.paths)
  end

  # Where Ruby goes from the call, per world (`ENV["Q"]` unset and set where a file reads it): `"a.rb:line"` for a
  # Ruby method entered, `:c` for a C method, `:outside` for a Ruby method outside the fixture's files. A method
  # entered counts when its name is the call's, `method_missing`, or `initialize` for `new`.
  def ruby_callees(fixture)
    worlds(fixture).flat_map do |world|
      Dir.mktmpdir("rigor-definition-typed-truth-") do |dir|
        dir = File.realpath(dir)
        fixture.files.each do |name, source|
          FileUtils.mkdir_p(File.dirname(File.join(dir, name)))
          File.write(File.join(dir, name), source)
        end
        RubyRun.stdout(program(fixture, dir, world), prelude: fixture.prelude).lines.map(&:chomp).map do |callee|
          next callee.to_sym if %w[c outside].include?(callee)

          callee
        end
      end
    end.uniq
  end

  def program(fixture, dir, world)
    name, source = fixture.files.first
    before = source[0, source.enum_for(:scan, fixture.needle).map { Regexp.last_match.begin(0) }.fetch(fixture.nth)]
    line = before.count("\n") + 1
    called = source[(before.size + fixture.offset)..][/\A\w+[?!=]?/]
    loads = fixture.files.keys.grep(/\.(rb|rake)\z/).map { |file| "load #{File.join(dir, file).dump}" }.join("\n")
    prefix = "#{dir}/".dump
    <<~RUBY
      #{'ENV["Q"] = "1"' if world}
      #{loads}
      seen = []
      names = [:#{called}, :method_missing#{', :initialize' if called == 'new'}]
      trace = TracePoint.new(:call, :c_call) do |tp|
        site = tp.event == :call ? caller_locations(2, 1)&.first : caller_locations(1, 1)&.first
        next unless site && site.path == #{File.join(dir, name).dump} && site.lineno == #{line}
        next unless names.include?(tp.callee_id)

        seen << if tp.event == :c_call then "c"
                elsif tp.path.start_with?(#{prefix}) then "\#{tp.path.delete_prefix(#{prefix})}:\#{tp.lineno}"
                else "outside"
                end
      end
      trace.enable { #{fixture.drive} }
      puts seen.uniq
    RUBY
  end

  def worlds(fixture) = fixture.files.values.any? { |source| source.include?('ENV["Q"]') } ? [false, true] : [false]

  # How an answer stands against Ruby's callees: `:refused`, `:holds` (a list or a location holding every callee
  # Ruby entered, which are all in the fixture's files) or `:wrong`.
  def verdict(answer, callees)
    return :refused if answer.is_a?(Symbol)

    callees.all? { |callee| callee.is_a?(String) && answer.include?(callee) } ? :holds : :wrong
  end
end
