#!/usr/bin/env ruby
# frozen_string_literal: true

# Verifies that every RBS file in a `ruby/gem_rbs_collection` checkout parses,
# translates through `Rigor::Inference::RbsTypeTranslator`, and builds an
# `Rigor::Environment::RbsLoader` environment without definition-build failures.
#
# Usage:
#   bundle exec ruby tool/check_gem_rbs_collection.rb [--workers N] [--markdown-summary PATH] <collection-dir>

$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))

require "etc"
require "optparse"
require "yaml"
require "rigor/environment"
require "rigor/inference/rbs_type_translator"

module CheckGemRbsCollection
  module_function

  Result = Struct.new(:file_count, :gem_dir_count, :type_count, :parse_failures,
                      :translation_failures, :env_failures, :duration_seconds, keyword_init: true) do
    def ok? = parse_failures.empty? && translation_failures.empty? && env_failures.empty?
  end

  def run(collection_dir, workers: default_workers, out: $stdout)
    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    gems_root = File.join(File.expand_path(collection_dir), "gems")
    raise ArgumentError, "gems directory not found: #{gems_root}" unless File.directory?(gems_root)

    files = Dir.glob(File.join(gems_root, "**", "*.rbs"))
    gem_dirs = Dir.glob(File.join(gems_root, "*", "*")).select { |d| File.directory?(d) }

    parse_failures, translation_failures, type_count = parse_and_translate_files(files, gems_root)
    env_failures = check_gem_environments(gem_dirs, gems_root, workers: workers)

    duration = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0).round(2)
    result = Result.new(
      file_count: files.size,
      gem_dir_count: gem_dirs.size,
      type_count: type_count,
      parse_failures: parse_failures,
      translation_failures: translation_failures,
      env_failures: env_failures,
      duration_seconds: duration
    )

    print_report(result, out: out)
    result
  end

  def parse_and_translate_files(files, gems_root)
    parse_failures = []
    translation_failures = []
    type_count = 0

    files.each do |file|
      rel = file.delete_prefix("#{gems_root}/")
      parsed = Rigor::Environment::RbsLoader.parse_signature_file(file)
      if parsed.nil?
        parse_failures << [rel, describe_parse_failure(file)]
        next
      end

      _, _, decls = parsed
      decls.each { |decl| type_count += check_decl_types(decl, rel, translation_failures) }
    end

    [parse_failures, translation_failures, type_count]
  end

  def default_workers
    [Etc.nprocessors, 4].min
  rescue StandardError
    1
  end

  def describe_parse_failure(file)
    content = File.read(file, encoding: "UTF-8")
    return "invalid UTF-8 encoding" unless content.valid_encoding?

    ::RBS::Parser.parse_signature(::RBS::Buffer.new(name: file, content: content))
    "unknown parse failure"
  rescue ::RBS::ParsingError => e
    e.message.to_s.lines.first.to_s.strip
  rescue StandardError => e
    "#{e.class}: #{e.message}"
  end

  def check_decl_types(decl, rel_path, failures)
    count = 0
    case decl
    when ::RBS::AST::Declarations::Class, ::RBS::AST::Declarations::Module, ::RBS::AST::Declarations::Interface
      decl.members.each do |member|
        count += check_member_types(member, rel_path, failures)
      end
    when ::RBS::AST::Declarations::Constant, ::RBS::AST::Declarations::Global, ::RBS::AST::Declarations::TypeAlias
      count += translate_one(decl.type, rel_path, decl.name.to_s, failures)
    end
    count
  end

  def check_member_types(member, rel_path, failures)
    case member
    when ::RBS::AST::Declarations::Base
      check_decl_types(member, rel_path, failures)
    when ::RBS::AST::Members::MethodDefinition
      count = 0
      member.overloads.each do |overload|
        overload.method_type.each_type do |type|
          count += translate_one(type, rel_path, member.name.to_s, failures)
        end
      end
      count
    when ::RBS::AST::Members::AttrReader, ::RBS::AST::Members::AttrWriter, ::RBS::AST::Members::AttrAccessor,
         ::RBS::AST::Members::InstanceVariable, ::RBS::AST::Members::ClassInstanceVariable,
         ::RBS::AST::Members::ClassVariable
      translate_one(member.type, rel_path, member.name.to_s, failures)
    else
      0
    end
  end

  def translate_one(rbs_type, rel_path, label, failures)
    Rigor::Inference::RbsTypeTranslator.translate(rbs_type)
    1
  rescue StandardError => e
    failures << [rel_path, label, rbs_type.to_s, "#{e.class}: #{e.message}"]
    1
  end

  def check_gem_environments(gem_dirs, gems_root, workers:)
    return [] if gem_dirs.empty?

    worker_count = workers.to_i.clamp(1, gem_dirs.size)
    return check_gem_slice(gem_dirs, gems_root) if worker_count == 1

    pipes = []
    slice_size = (gem_dirs.size.to_f / worker_count).ceil
    gem_dirs.each_slice(slice_size) do |slice|
      reader, writer = IO.pipe
      pid = Process.fork do
        reader.close
        $stderr.reopen(File::NULL)
        failures = check_gem_slice(slice, gems_root)
        Marshal.dump(failures, writer)
        writer.close
        exit!(0)
      end
      writer.close
      pipes << [pid, reader]
    end

    pipes.flat_map do |pid, reader|
      data = Marshal.load(reader) # rubocop:disable Security/MarshalLoad
      reader.close
      Process.waitpid(pid)
      data
    end
  end

  def check_gem_slice(gem_dirs, gems_root)
    failures = []
    gem_dirs.each do |dir|
      rel = dir.delete_prefix("#{gems_root}/")
      libs = libraries_for_gem_dir(dir)
      loader = Rigor::Environment::RbsLoader.new(
        libraries: libs,
        signature_paths: [dir],
        library_signature_paths: [dir]
      )
      loader.each_known_class_name.take(1)
      build_failures = loader.definition_build_failures
      unless build_failures.empty?
        failures << [rel, "definition_build_failures", build_failures.map { |f| "#{f[0]} (#{f[1]})" }.join(", ")]
      end
    rescue StandardError => e
      failures << [rel, e.class.to_s, e.message]
    end
    failures
  end

  def libraries_for_gem_dir(dir)
    libs = Rigor::Environment::DEFAULT_LIBRARIES.dup
    manifest_path = File.join(dir, "manifest.yaml")
    return libs unless File.exist?(manifest_path)

    manifest = YAML.safe_load_file(manifest_path) || {}
    Array(manifest["dependencies"]).each do |dep|
      name = dep.is_a?(Hash) ? dep["name"] : nil
      next unless name && !libs.include?(name)
      next unless ::RBS::Repository::DEFAULT_STDLIB_ROOT.join(name).directory?

      libs << name
    end
    libs
  end

  def print_report(result, out:)
    out.puts format(
      "gem_rbs_collection check: %d files, %d gem dirs, %d types in %.2fs — " \
      "parse_failures=%d translation_failures=%d env_failures=%d",
      result.file_count, result.gem_dir_count, result.type_count, result.duration_seconds,
      result.parse_failures.size, result.translation_failures.size, result.env_failures.size
    )
    result.parse_failures.each { |rel, msg| out.puts "  [PARSE] #{rel}: #{msg}" }
    result.translation_failures.each { |rel, lbl, typ, msg| out.puts "  [TRANSLATE] #{rel} (#{lbl}: #{typ}): #{msg}" }
    result.env_failures.each { |rel, kind, msg| out.puts "  [ENV] #{rel} (#{kind}): #{msg}" }
  end

  def format_markdown_summary(result)
    status = result.ok? ? "PASS" : "FAIL"
    lines = [
      "## gem_rbs_collection RBS parse check (#{status})",
      "",
      "| Metric | Value |",
      "| --- | --- |",
      "| RBS files checked | #{result.file_count} |",
      "| Gem versions checked | #{result.gem_dir_count} |",
      "| Types translated | #{result.type_count} |",
      "| Parse failures | #{result.parse_failures.size} |",
      "| Translation failures | #{result.translation_failures.size} |",
      "| Environment build failures | #{result.env_failures.size} |",
      "| Duration | #{result.duration_seconds}s |"
    ]

    append_failure_section(lines, "Parse failures", result.parse_failures) { |rel, msg| "`#{rel}`: #{msg}" }
    append_failure_section(lines, "Translation failures", result.translation_failures) do |rel, lbl, typ, msg|
      "`#{rel}` (`#{lbl}` / `#{typ}`): #{msg}"
    end
    append_failure_section(lines, "Environment build failures", result.env_failures) do |rel, kind, msg|
      "`#{rel}` (`#{kind}`): #{msg}"
    end

    "#{lines.join("\n")}\n"
  end

  def append_failure_section(lines, title, items)
    return if items.empty?

    lines << "" << "### #{title}" << ""
    items.first(50).each { |item| lines << "- #{yield(*item)}" }
  end
end

if $PROGRAM_NAME == __FILE__
  options = { workers: CheckGemRbsCollection.default_workers, markdown_summary: nil }
  OptionParser.new do |opts|
    opts.banner = "Usage: #{$PROGRAM_NAME} [options] <collection-dir>"
    opts.on("--workers N", Integer, "Number of worker processes") { |n| options[:workers] = n }
    opts.on("--markdown-summary PATH", String, "Write Markdown summary to PATH") do |path|
      options[:markdown_summary] = path
    end
  end.parse!

  collection_dir = ARGV.shift || abort("Missing <collection-dir>")
  result = CheckGemRbsCollection.run(collection_dir, workers: options[:workers])
  if options[:markdown_summary]
    File.write(options[:markdown_summary], CheckGemRbsCollection.format_markdown_summary(result))
  end
  exit(result.ok? ? 0 : 1)
end
