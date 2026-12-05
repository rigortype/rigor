# frozen_string_literal: true

# The release lockfile (#2754, ADR-27 WD9 and WD10): for one published `rigortype` version, resolves the Gemfile a
# pinned bundle or the VS Code extension's managed Rigor installs it from, and checks that `bundle install --frozen`
# accepts the result. `.github/workflows/release-lockfile.yml` runs it when a release is published and attaches the
# three files `lock` writes to that GitHub release; on a pull request that touches it, it is a dry run.
#
#   ruby tool/release_lockfile.rb lock --out DIR [--version X.Y.Z] [--latest-if-unpublished]
#   ruby tool/release_lockfile.rb verify --dir DIR --version X.Y.Z
#
# `lock` writes rigortype-X.Y.Z.Gemfile, rigortype-X.Y.Z.Gemfile.lock and rigortype-X.Y.Z.SHA256SUMS (over the other
# two) into DIR. It exits 75 while rubygems.org does not serve the version yet, so the workflow can wait for it, and
# with --latest-if-unpublished takes the newest published version instead. `verify` checks the three files the way
# the extension does, then installs them frozen into a scratch directory and runs `rigor version`. Both need only
# Ruby and Bundler, never this repository's bundle. editors/vscode/src/releaseLock.ts reads the same files.

require "digest"
require "fileutils"
require "json"
require "net/http"
require "rbconfig"
require "tmpdir"

module ReleaseLockfile
  module_function

  SOURCE = "https://rubygems.org"
  # Every platform the managed Rigor runs on, and `ruby` for any other. The gems are platform-independent today;
  # one that later ships a precompiled variant is then locked, with its checksum, for each of these.
  PLATFORMS = %w[ruby x86_64-linux aarch64-linux x86_64-darwin arm64-darwin x64-mingw-ucrt].freeze
  VERSIONS_API = "https://rubygems.org/api/v1/versions/rigortype.json"
  TEMPFAIL = 75
  RELEASE_VERSION = /\A\d+\.\d+\.\d+\z/
  REQUIREMENT = /\A(?:(?:[<>]=?|!=|~>|=) ?)?\d+(?:\.\d+)*\z/
  SHA256 = /\A[0-9a-f]{64}\z/

  class Error < StandardError; end

  def asset_names(version)
    base = "rigortype-#{version}"
    { gemfile: "#{base}.Gemfile", lockfile: "#{base}.Gemfile.lock", sums: "#{base}.SHA256SUMS" }
  end

  # The Gemfile the lockfile is resolved from. `ruby_requirement` is the released gem's `required_ruby_version`; the
  # extension checks a fetched Gemfile against this shape line by line, so nothing in it runs but these three calls.
  def gemfile(version, ruby_requirement)
    ruby_line = ruby_requirement.empty? ? "" : "ruby #{ruby_requirement.map { |r| %("#{r}") }.join(', ')}\n"
    <<~GEMFILE
      # rigortype #{version}, as its release lockfile was resolved (#2754). Install it with
      # BUNDLE_FROZEN=true: Bundler then installs exactly the locked gems and checks
      # each gem it downloads against the lockfile's CHECKSUMS.
      source "#{SOURCE}"
      #{ruby_line}gem "rigortype", "= #{version}"
    GEMFILE
  end

  # Why `text` is not a Gemfile `gemfile` could have written for `version`; empty when it is.
  def gemfile_problems(text, version)
    counts = Hash.new(0)
    problems = text.each_line(chomp: true).filter_map do |line|
      next if line.strip.empty? || line.start_with?("#")

      kind = gemfile_line_kind(line, version)
      counts[kind] += 1 if kind
      "unexpected line #{line.inspect}" unless kind
    end
    problems << %(no `gem "rigortype", "= #{version}"` line) if counts[:gem].zero?
    problems << %(no `source "#{SOURCE}"` line) if counts[:source].zero?
    problems.concat(counts.select { |_, n| n > 1 }.map { |kind, _| "more than one #{kind} line" })
  end

  def gemfile_line_kind(line, version)
    return :source if line == %(source "#{SOURCE}")
    return :gem if line == %(gem "rigortype", "= #{version}")

    requirements = line.delete_prefix("ruby ").split(", ") if line.start_with?("ruby ")
    :ruby if requirements&.all? { |r| r.start_with?('"') && r.end_with?('"') && r[1..-2].match?(REQUIREMENT) }
  end

  # The lockfile's sections, `{ "GEM" => [body lines] }`, or nil when a body line precedes every header or a header
  # repeats.
  def sections(text)
    result = {}
    current = nil
    text.each_line(chomp: true) do |line|
      next if line.strip.empty?

      if line.start_with?(" ")
        return nil unless current

        current << line
      else
        return nil if result.key?(line)

        current = result[line] = []
      end
    end
    result
  end

  # Why `text` is not a lockfile that pins exactly `rigortype (= version)`, from rubygems.org alone, with a SHA256
  # checksum for every gem; empty when it is.
  def lockfile_problems(text, version)
    parts = sections(text)
    return ["not a lockfile (a body line before any section, or a repeated section)"] unless parts

    problems = ["GIT", "PATH", "PLUGIN SOURCE"].select { |name| parts.key?(name) }.map { |name| "a #{name} source" }
    gem = parts.fetch("GEM", [])
    remotes = gem.filter_map { |line| line.delete_prefix("  remote: ") if line.start_with?("  remote: ") }
    problems << "the remotes are #{remotes.inspect}, not [\"#{SOURCE}/\"]" unless remotes == ["#{SOURCE}/"]
    specs = gem.filter_map { |line| line[/\A {4}(\S+ \([^)]+\))\z/, 1] }
    problems << "no rigortype (#{version}) among the locked gems" unless specs.include?("rigortype (#{version})")
    dependencies = parts.fetch("DEPENDENCIES", []).map(&:strip)
    unless dependencies == ["rigortype (= #{version})"]
      problems << "the dependencies are #{dependencies.inspect}, not [\"rigortype (= #{version})\"]"
    end
    problems.concat(checksum_problems(parts["CHECKSUMS"], specs))
  end

  def checksum_problems(lines, specs)
    return ["no CHECKSUMS section"] unless lines

    sums = lines.to_h do |line|
      gem, digests = line.strip.split(/(?<=\)) /, 2)
      [gem, digests.to_s.split(",").filter_map { |d| d.delete_prefix("sha256=") if d.start_with?("sha256=") }]
    end
    specs.reject { |spec| sums.fetch(spec, []).any? { |d| d.match?(SHA256) } }
         .map { |spec| "no SHA256 checksum for #{spec}" }
  end

  # `sha256sum` format, which `sha256sum -c` and `shasum -a 256 -c` read: `{ name => contents }`.
  def sums(files)
    files.sort.map { |name, contents| "#{Digest::SHA256.hexdigest(contents)}  #{name}\n" }.join
  end

  # Why `text` does not hold the digest of each of `files` (`{ name => contents }`); empty when it does.
  def sums_problems(text, files)
    listed = text.each_line(chomp: true).to_h do |line|
      digest, name = line.split(/ [ *]/, 2)
      [name, digest]
    end
    files.filter_map do |name, contents|
      if !listed.key?(name) then "#{name} is not listed"
      elsif listed[name] != Digest::SHA256.hexdigest(contents) then "#{name} does not match its SHA256"
      end
    end
  end

  # The environment for Bundler: nothing inherited that redirects Ruby, RubyGems or Bundler (as the extension
  # drops it), the Bundler `bundle` runs (`BUNDLE_VERSION=system`) rather than the one the lockfile's `BUNDLED WITH`
  # names, which Bundler would otherwise download and restart with, and `extra`.
  def bundle_env(gemfile, extra = {})
    cleared = ENV.keys.select do |k|
      k.start_with?("BUNDLE_", "BUNDLER_") || %w[GEM_HOME GEM_PATH RUBYOPT RUBYLIB].include?(k)
    end
    cleared.to_h { |k| [k, nil] }.merge(
      "BUNDLE_GEMFILE" => gemfile, "BUNDLE_IGNORE_CONFIG" => "1", "BUNDLE_VERSION" => "system",
      "BUNDLE_IGNORE_MESSAGES" => "true"
    ).merge(extra)
  end

  def bundle(env, *args)
    command = [RbConfig.ruby, Gem.bin_path("bundler", "bundle"), *args]
    puts "$ bundle #{args.join(' ')}"
    output = IO.popen(env, command, err: %i[child out], &:read)
    puts output
    [output, Process.last_status.success?]
  end

  # The published version's `[required_ruby_version, sha256]`, or nil while rubygems.org does not list it.
  def published(version, fetch: method(:fetch_versions))
    entry = fetch.call.find { |v| v["number"] == version && v["platform"] == "ruby" }
    return unless entry

    [entry["ruby_version"].to_s.split(", ").reject { |r| r.empty? || r == ">= 0" }, entry["sha"]]
  end

  def fetch_versions
    response = Net::HTTP.get_response(URI(VERSIONS_API))
    raise Error, "#{VERSIONS_API} answered #{response.code}" unless response.is_a?(Net::HTTPSuccess)

    JSON.parse(response.body)
  end

  def latest_release(fetch: method(:fetch_versions))
    fetch.call.map { |v| v["number"] }.grep(RELEASE_VERSION)
         .max_by { |n| Gem::Version.new(n) }
  end

  def lock(out:, version:, latest_if_unpublished: false)
    found = published(version)
    if found.nil? && latest_if_unpublished
      latest = latest_release
      puts "rigortype #{version} is not on rubygems.org; a dry run with the newest release, #{latest}"
      version = latest
      found = published(version)
    end
    unless found
      warn "rigortype #{version} is not on rubygems.org yet"
      return TEMPFAIL
    end

    ruby_requirement, gem_sha = found
    Dir.mktmpdir("release-lockfile") do |dir|
      File.write(File.join(dir, "Gemfile"), gemfile(version, ruby_requirement))
      output, ok = bundle(bundle_env(File.join(dir, "Gemfile")), "lock", "--add-platform", *PLATFORMS)
      return output.include?("Could not find gem 'rigortype") ? TEMPFAIL : 1 unless ok

      write_assets(out, version, File.read(File.join(dir, "Gemfile")), File.read(File.join(dir, "Gemfile.lock")),
                   gem_sha)
    end
  end

  def write_assets(out, version, gemfile_text, lockfile_text, gem_sha)
    problems = lockfile_problems(lockfile_text, version)
    locked_sha = lockfile_text[/^  rigortype \(#{Regexp.escape(version)}\) (?:\S*,)?sha256=(\h{64})/, 1]
    problems << "rigortype's locked checksum is not the published #{gem_sha}" if gem_sha && locked_sha != gem_sha
    return report(problems) unless problems.empty?

    names = asset_names(version)
    files = { names[:gemfile] => gemfile_text, names[:lockfile] => lockfile_text }
    FileUtils.mkdir_p(out)
    files.merge(names[:sums] => sums(files)).each { |name, text| File.binwrite(File.join(out, name), text) }
    puts "wrote #{files.keys.join(', ')} and #{names[:sums]} for rigortype #{version} into #{out}"
    0
  end

  def verify(dir:, version:)
    names = asset_names(version)
    texts = names.transform_values { |name| File.binread(File.join(dir, name)) }
    problems = sums_problems(texts[:sums], names[:gemfile] => texts[:gemfile], names[:lockfile] => texts[:lockfile])
    problems.concat(gemfile_problems(texts[:gemfile], version), lockfile_problems(texts[:lockfile], version))
    return report(problems) unless problems.empty?

    Dir.mktmpdir("release-lockfile-verify") do |work|
      gemfile = File.join(work, "Gemfile")
      File.binwrite(gemfile, texts[:gemfile])
      File.binwrite("#{gemfile}.lock", texts[:lockfile])
      env = bundle_env(gemfile, "BUNDLE_FROZEN" => "true", "BUNDLE_PATH" => File.join(work, "bundle"))
      _, installed = bundle(env, "install")
      return report(["`bundle install` with BUNDLE_FROZEN=true failed"]) unless installed

      printed, ran = bundle(env, "exec", "rigor", "version")
      unless ran && printed.match?(/^rigor #{Regexp.escape(version)}$/)
        return report(["`rigor version` printed #{printed.strip.inspect}"])
      end
      unless File.binread("#{gemfile}.lock") == texts[:lockfile]
        return report(["the frozen install rewrote the lockfile"])
      end
    end
    puts "rigortype #{version}: the release lockfile installs frozen and runs"
    0
  end

  def report(problems)
    problems.each { |problem| warn "release lockfile: #{problem}" }
    1
  end

  def main(argv)
    command = argv.shift
    options = {}
    until argv.empty?
      case (arg = argv.shift)
      when "--out", "--dir", "--version" then options[arg.delete_prefix("--").to_sym] = argv.shift
      when "--latest-if-unpublished" then options[:latest_if_unpublished] = true
      else return usage("unknown argument #{arg}")
      end
    end
    version = options[:version] || current_version
    return usage("not a release version: #{version.inspect}") unless version.to_s.match?(RELEASE_VERSION)

    case command
    when "lock" then if options[:out]
                       lock(out: options[:out], version: version,
                            **options.slice(:latest_if_unpublished))
                     else
                       usage("lock needs --out")
                     end
    when "verify" then options[:dir] ? verify(dir: options[:dir], version: version) : usage("verify needs --dir")
    else usage("unknown command #{command.inspect}")
    end
  rescue Error, SystemCallError, IOError, JSON::ParserError => e
    report([e.message])
  end

  def current_version
    File.read(File.expand_path("../lib/rigor/version.rb", __dir__))[/VERSION = "([^"]+)"/, 1]
  end

  def usage(message)
    warn message
    warn "usage: ruby tool/release_lockfile.rb lock --out DIR [--version X.Y.Z] [--latest-if-unpublished]"
    warn "       ruby tool/release_lockfile.rb verify --dir DIR --version X.Y.Z"
    2
  end
end

exit ReleaseLockfile.main(ARGV.dup) if $PROGRAM_NAME == __FILE__
