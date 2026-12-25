# frozen_string_literal: true

require "spec_helper"
require "json"
require "open3"
require "rbconfig"

# Issue #4239 — the class-object argument rule calls two classes apart when neither RBS chain holds the other, which is
# also true of two names Ruby binds to one object (`Errno::EAGAIN` and `Errno::EWOULDBLOCK`, declared as two classes).
# This groups the core and stdlib class names by the object they load as and fails on a pair
# `ClassObjectFlow.one_object?` misses.
#
# It runs in a subprocess because it requires every library it checks, and a class those requires define would change
# answers elsewhere in the suite.
RSpec.describe "ClassObjectFlow names of one object" do
  let(:script) do
    <<~'RUBY'
      require "rbs"
      require "json"
      libraries = ARGV
      libraries.each do |library|
        require library.tr("-", "/")
      rescue LoadError, StandardError
        nil
      end
      loader = RBS::EnvironmentLoader.new
      libraries.each { |library| loader.add(library: library) if loader.has_library?(library: library, version: nil) }
      env = RBS::Environment.from_loader(loader).resolve_type_names
      roots = [RBS::EnvironmentLoader::DEFAULT_CORE_ROOT, RBS::Repository::DEFAULT_STDLIB_ROOT].map { |root| "#{root}/" }
      names_by_object = Hash.new { |hash, key| hash[key] = [] }.compare_by_identity
      env.class_decls.each do |type_name, entry|
        next unless entry.is_a?(RBS::Environment::ClassEntry)

        decl = entry.respond_to?(:primary_decl) ? entry.primary_decl : entry.primary.decl
        next unless roots.any? { |root| decl.location&.buffer&.name.to_s.start_with?(root) }

        name = type_name.to_s.delete_prefix("::")
        runtime = begin
          Object.const_get(name)
        rescue NameError, LoadError
          nil
        end
        names_by_object[runtime] << name if runtime.instance_of?(Class)
      end
      puts JSON.generate(names_by_object.values.select { |names| names.size > 1 }.map(&:sort).sort)
    RUBY
  end

  let(:libraries) do
    (Rigor::Environment::DEFAULT_LIBRARIES + %w[set weakref ostruct socket net-http zlib openssl json]).uniq
  end

  let(:groups) do
    output, error, status = Open3.capture3(RbConfig.ruby, "-e", script, *libraries)
    raise "name probe failed: #{error}" unless status.success?

    JSON.parse(output.lines.last)
  end

  it "finds no two names of one class outside what the rule withholds" do
    # Not vacuous: the Errno names that share an errno, and the listed names rbs declares on both sides.
    expect(groups.flatten).to include("Errno::EAGAIN", "OpenSSL::PKey::DHError", "JSON::State")

    pairs = groups.flat_map { |names| names.combination(2).to_a }
    uncovered = pairs.reject { |left, right| Rigor::Analysis::CheckRules::ClassObjectFlow.one_object?(left, right) }
    expect(uncovered).to be_empty,
                         "Ruby binds these pairs of names to one class and RBS declares each on its own: " \
                         "#{uncovered.inspect}. Add them to ClassObjectFlow::ONE_OBJECT_NAMES, or the rule calls " \
                         "two names of one class apart."
  end
end
