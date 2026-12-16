#!/usr/bin/env ruby
# frozen_string_literal: true

# Verifies that every RBS file in a `ruby/gem_rbs_collection` checkout parses,
# translates through `Rigor::Inference::RbsTypeTranslator`, and builds an
# `Rigor::Environment::RbsLoader` environment without unrecoverable errors,
# quarantined signatures, or definition-build failures.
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
  Result = Struct.new(:file_count, :gem_dir_count, :type_count, :parse_failures,
                      :translation_failures, :env_failures, :duration_seconds, keyword_init: true) do
    def ok? = parse_failures.empty? && translation_failures.empty? && env_failures.empty?
  end

  # Missing cross-gem dependencies are expected when loading a single gem-version
  # directory in isolation (`manifest.yaml` only records stdlib dependencies).
  EXTERNAL_DEP_ERRORS = Set[
    "RBS::NoMixinFoundError",
    "RBS::NoSuperclassFoundError",
    "RBS::NoTypeFoundError"
  ].freeze

  module_function

  def run(collection_dir, workers: default_workers, out: $stdout)
    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    gems_root = File.join(File.expand_path(collection_dir), "gems")
    raise ArgumentError, "gems directory not found: #{gems_root}" unless File.directory?(gems_root)

    files = Dir.glob(File.join(gems_root, "**", "*.rbs"), sort: true)
    gem_dirs = Dir.glob(File.join(gems_root, "*", "*"), sort: true).select { |d| File.directory?(d) }

    parse_failures, translation_failures, type_count, gem_classes = parse_and_translate_files(files, gems_root)
    env_failures = EnvCheck.run(gem_dirs, gems_root, gem_classes, workers: workers)

    result = Result.new(
      file_count: files.size,
      gem_dir_count: gem_dirs.size,
      type_count: type_count,
      parse_failures: parse_failures,
      translation_failures: translation_failures,
      env_failures: env_failures,
      duration_seconds: (Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0).round(2)
    )
    Report.print(result, out: out)
    result
  end

  def default_workers
    [Etc.nprocessors, 4].min
  rescue StandardError
    1
  end

  def parse_and_translate_files(files, gems_root)
    parse_failures = []
    translation_failures = []
    type_count = 0
    gem_classes = Hash.new { |h, k| h[k] = [] }

    files.each do |file|
      rel = file.delete_prefix("#{gems_root}/")
      parsed = Rigor::Environment::RbsLoader.parse_signature_file(file)
      if parsed.nil?
        parse_failures << [rel, describe_parse_failure(file)]
        next
      end

      _, _, decls = parsed
      gem_rel = rel.split("/", 3).first(2).join("/")
      hidden = rel.split("/").any? { |seg| seg.start_with?("_") }
      decls.each do |decl|
        type_count += TypeCheck.check_decl(decl, rel, translation_failures)
        TypeCheck.collect_class_names(decl, gem_classes[gem_rel]) unless hidden
      end
    end

    [parse_failures, translation_failures, type_count, gem_classes]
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

  module TypeCheck
    module_function

    def collect_class_names(decl, out, prefix = nil)
      return unless decl.is_a?(::RBS::AST::Declarations::Class) || decl.is_a?(::RBS::AST::Declarations::Module)

      raw = decl.name.to_s
      full = raw.start_with?("::") || prefix.nil? ? raw.delete_prefix("::") : "#{prefix}::#{raw}"
      out << full
      decl.members.each do |member|
        collect_class_names(member, out, full) if member.is_a?(::RBS::AST::Declarations::Base)
      end
    end

    def check_decl(decl, rel_path, failures)
      case decl
      when ::RBS::AST::Declarations::Class, ::RBS::AST::Declarations::Module, ::RBS::AST::Declarations::Interface
        check_container_decl(decl, rel_path, failures)
      when ::RBS::AST::Declarations::TypeAlias
        count = translate_params(decl.type_params, rel_path, decl.name.to_s, failures)
        count + translate_one(decl.type, rel_path, decl.name.to_s, failures)
      when ::RBS::AST::Declarations::Constant, ::RBS::AST::Declarations::Global
        translate_one(decl.type, rel_path, decl.name.to_s, failures)
      else
        0
      end
    end

    def check_container_decl(decl, rel_path, failures)
      label = decl.name.to_s
      count = translate_params(decl.type_params, rel_path, label, failures)
      if decl.respond_to?(:super_class) && decl.super_class
        decl.super_class.args.each { |arg| count += translate_one(arg, rel_path, label, failures) }
      end
      if decl.respond_to?(:self_types)
        decl.self_types.each { |st| st.args.each { |arg| count += translate_one(arg, rel_path, label, failures) } }
      end
      decl.members.each { |member| count += check_member(member, rel_path, failures) }
      count
    end

    def translate_params(type_params, rel_path, label, failures)
      count = 0
      Array(type_params).each do |param|
        count += translate_one(param.upper_bound, rel_path, label, failures) if param.upper_bound
        if param.respond_to?(:default_type) && param.default_type
          count += translate_one(param.default_type, rel_path, label, failures)
        end
      end
      count
    end

    def check_member(member, rel_path, failures)
      case member
      when ::RBS::AST::Declarations::Base
        check_decl(member, rel_path, failures)
      when ::RBS::AST::Members::MethodDefinition
        check_method_member(member, rel_path, failures)
      when ::RBS::AST::Members::Include, ::RBS::AST::Members::Extend, ::RBS::AST::Members::Prepend
        member.args.sum { |arg| translate_one(arg, rel_path, member.name.to_s, failures) }
      when ::RBS::AST::Members::AttrReader, ::RBS::AST::Members::AttrWriter, ::RBS::AST::Members::AttrAccessor,
           ::RBS::AST::Members::InstanceVariable, ::RBS::AST::Members::ClassInstanceVariable,
           ::RBS::AST::Members::ClassVariable
        translate_one(member.type, rel_path, member.name.to_s, failures)
      else
        0
      end
    end

    def check_method_member(member, rel_path, failures)
      count = 0
      member.overloads.each do |overload|
        mt = overload.method_type
        count += translate_params(mt.type_params, rel_path, member.name.to_s, failures)
        mt.each_type { |type| count += translate_one(type, rel_path, member.name.to_s, failures) }
      end
      count
    end

    def translate_one(rbs_type, rel_path, label, failures)
      Rigor::Inference::RbsTypeTranslator.translate(rbs_type)
      1
    rescue StandardError => e
      failures << [rel_path, label, rbs_type.to_s, "#{e.class}: #{e.message}"]
      1
    end
  end

  module EnvCheck
    module_function

    def run(gem_dirs, gems_root, gem_classes, workers:)
      return [] if gem_dirs.empty?

      bundled = bundled_gem_names
      external_classes = build_external_class_index(gem_classes)
      worker_count = workers.to_i.clamp(1, gem_dirs.size)
      return check_slice(gem_dirs, gems_root, gem_classes, bundled, external_classes) if worker_count == 1

      forked_check(gem_dirs, gems_root, gem_classes, bundled, external_classes, worker_count)
    end

    def build_external_class_index(gem_classes)
      index = Set.new
      gem_classes.each_value { |names| names.each { |name| index << name } }
      index
    end

    def forked_check(gem_dirs, gems_root, gem_classes, bundled, external_classes, worker_count)
      pipes = []
      slice_size = (gem_dirs.size.to_f / worker_count).ceil
      gem_dirs.each_slice(slice_size) do |slice|
        reader, writer = IO.pipe
        pid = Process.fork do
          reader.close
          Marshal.dump(check_slice(slice, gems_root, gem_classes, bundled, external_classes), writer)
          writer.close
          exit!(0)
        end
        writer.close
        pipes << [pid, reader, slice]
      end

      collect_worker_results(pipes, gems_root)
    end

    def collect_worker_results(pipes, gems_root)
      failures = []
      pipes.each do |pid, reader, slice|
        data = begin
          Marshal.load(reader) # rubocop:disable Security/MarshalLoad
        rescue EOFError
          nil
        ensure
          reader.close
        end
        _, status = Process.waitpid2(pid)
        if data && status.success?
          failures.concat(data)
        else
          label = slice.first.delete_prefix("#{gems_root}/")
          failures << [label, "WorkerError", "worker exited abnormally (status=#{status.exitstatus || status.termsig})"]
        end
      end
      failures
    end

    def check_slice(gem_dirs, gems_root, gem_classes, bundled, external_classes)
      failures = []
      gem_dirs.each do |dir|
        rel = dir.delete_prefix("#{gems_root}/")
        gem_name = rel.split("/").first
        # Gems already bundled by Rigor (`DEFAULT_LIBRARIES` / `data/vendored_gem_sigs`) are
        # intentionally skipped by `RbsCollectionDiscovery` to avoid double-declaration collisions.
        next if bundled.include?(gem_name)

        local_classes = gem_classes[rel].to_set
        check_one_gem(dir, rel, gem_classes[rel], external_classes - local_classes, failures)
      end
      failures
    end

    def check_one_gem(dir, rel, class_names, other_gem_classes, failures)
      loader = with_silenced_stderr do
        l = Rigor::Environment::RbsLoader.new(
          libraries: libraries_for_gem_dir(dir),
          signature_paths: [dir],
          library_signature_paths: [dir]
        )
        l.each_known_class_name.take(1)
        class_names.uniq.each do |cname|
          l.instance_definition(cname)
          l.singleton_definition(cname)
        end
        l
      end

      record_loader_failures(rel, loader, other_gem_classes, failures)
    rescue StandardError => e
      failures << [rel, e.class.to_s, e.message]
    end

    def with_silenced_stderr
      saved = $stderr.dup
      $stderr.reopen(File::NULL)
      yield
    ensure
      $stderr.reopen(saved)
      saved&.close
    end

    def record_loader_failures(rel, loader, other_gem_classes, failures)
      if loader.env_build_failure
        err_class, err_msg, = loader.env_build_failure
        failures << [rel, "env_build_failure", "#{err_class}: #{err_msg}"]
      end

      quarantined = loader.quarantined_signatures
      unless quarantined.empty?
        failures << [rel, "quarantined_signatures", quarantined.map { |path, msg| "#{path}: #{msg}" }.join("; ")]
      end

      def_failures = loader.definition_build_failures.reject do |f|
        EXTERNAL_DEP_ERRORS.include?(f[1].to_s) && other_gem_classes.include?(f[2].to_s.delete_prefix("::"))
      end
      return if def_failures.empty?

      failures << [rel, "definition_build_failures", def_failures.map { |f| "#{f[0]} (#{f[1]})" }.join(", ")]
    end

    def bundled_gem_names
      vendored_dir = File.expand_path("../data/vendored_gem_sigs", __dir__)
      vendored = if File.directory?(vendored_dir)
                   Dir.children(vendored_dir).select { |c| File.directory?(File.join(vendored_dir, c)) }
                 else
                   []
                 end
      (Rigor::Environment::DEFAULT_LIBRARIES + vendored).to_set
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
  end

  module Report
    module_function

    def print(result, out:)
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
        "## gem_rbs_collection RBS check (#{status})",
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
      append_failure_sections(lines, result)
      "#{lines.join("\n")}\n"
    end

    def append_failure_sections(lines, result)
      append_section(lines, "Parse failures", result.parse_failures) { |rel, msg| "#{inline_code(rel)}: #{msg}" }
      append_section(lines, "Translation failures", result.translation_failures) do |rel, lbl, typ, msg|
        "#{inline_code(rel)} (#{inline_code(lbl)} / #{inline_code(typ)}): #{msg}"
      end
      append_section(lines, "Environment build failures", result.env_failures) do |rel, kind, msg|
        "#{inline_code(rel)} (#{inline_code(kind)}): #{msg}"
      end
    end

    def append_section(lines, title, items)
      return if items.empty?

      lines << "" << "### #{title}" << ""
      items.first(50).each { |item| lines << "- #{yield(*item)}" }
      lines << "- … and #{items.size - 50} more" if items.size > 50
    end

    def inline_code(text)
      str = text.to_s
      return "`#{str}`" unless str.include?("`")

      max_run = str.scan(/`+/).map(&:length).max || 1
      fence = "`" * (max_run + 1)
      "#{fence} #{str} #{fence}"
    end
  end

  def self.format_markdown_summary(result)
    Report.format_markdown_summary(result)
  end
end

if $PROGRAM_NAME == __FILE__
  options = { workers: CheckGemRbsCollection.default_workers, markdown_summary: nil }
  OptionParser.new do |opts|
    opts.banner = "Usage: #{$PROGRAM_NAME} [options] <collection-dir>"
    opts.on("--workers N", Integer, "Number of worker processes") { |n| options[:workers] = n }
    opts.on("--markdown-summary PATH", String, "Append Markdown summary to PATH") do |path|
      options[:markdown_summary] = path
    end
  end.parse!

  collection_dir = ARGV.shift || abort("Missing <collection-dir>")
  abort("Unexpected extra arguments: #{ARGV.join(' ')}") unless ARGV.empty?

  result = CheckGemRbsCollection.run(collection_dir, workers: options[:workers])
  if options[:markdown_summary]
    File.write(options[:markdown_summary], CheckGemRbsCollection.format_markdown_summary(result), mode: "a")
  end
  exit(result.ok? ? 0 : 1)
end
