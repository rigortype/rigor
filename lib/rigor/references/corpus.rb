# frozen_string_literal: true

require_relative "../analysis/reachability/project_files"

module Rigor
  module References
    # ADR-136 WD1's corpus: every text file under the project root, dotfiles included, outside
    # {Analysis::Reachability::ProjectFiles::VENDOR_DIRS}, the checkout's submodules and git-ignored paths, each with
    # one kind.
    #
    # It is wider than `paths:` on purpose: red-team fixture A4 calls a method from `exe/report` and a `Rakefile`,
    # which a `**/*.rb` glob does not reach. `rigor unused` reads references from the same Ruby test
    # ({.ruby_name?}, {.ruby_shebang?}), over its own walk.
    #
    # Inside a git work tree the file list is `git ls-files --cached --others --exclude-standard`, which applies
    # `.gitignore`, `.git/info/exclude` and the user's global excludes the way git does. Outside one (or without a
    # `git` executable) it is a directory walk, and nothing is ignored but the vendor trees. Nothing here writes:
    # `rev-parse`, `check-ignore` and `ls-files` take no lock and leave the index alone. The child still runs with
    # `GIT_OPTIONAL_LOCKS=0`, a guard against a git that would refresh the index for a read.
    class Corpus
      # Extensions read as Ruby source.
      RUBY_EXTENSIONS = %w[.rb .rake .ru .gemspec .thor .jbuilder .builder .rabl .rbi].freeze

      # Extension-less (or dotfile) basenames read as Ruby source: the `*file` DSLs and the REPL init files.
      RUBY_BASENAMES = %w[
        Rakefile rakefile Gemfile Guardfile Capfile Thorfile Vagrantfile Berksfile Dangerfile Steepfile Brewfile
        Podfile Fastfile Appfile Matchfile Pluginfile Puppetfile Deliverfile Snapfile Scanfile Gymfile
        .irbrc .pryrc .simplecov
      ].freeze

      # Extensions of templates, which are word-scanned (`mention.template`) until #2731 types them.
      TEMPLATE_EXTENSIONS = %w[.erb .rhtml .haml .slim .liquid].freeze

      # The Rigor configuration files whose keys can spell `Owner#name` (`mention.rigor-config`).
      RIGOR_CONFIG_BASENAMES = %w[.rigor.yml .rigor.dist.yml .rigor-effects.yml].freeze

      # A first line naming Ruby as the interpreter: `#!/usr/bin/env ruby`, `#!/usr/bin/ruby -w`, `#! ruby`,
      # `#!/usr/bin/env -S ruby -w`, `ruby3.4`, `jruby`, `truffleruby`.
      RUBY_SHEBANG = %r{\A#!(?:[^\n]*[ \t/])?(?:j|truffle)?ruby[\d.]*(?:\s|\z)}n

      # git's own heuristic: a NUL byte in the first 8000 bytes makes a file binary.
      BINARY_PROBE_BYTES = 8000

      # Bytes of a file's head that {.ruby_shebang?} reads: the shebang is on the first line.
      SHEBANG_PROBE_BYTES = 512

      # The kinds, in the order WD1 lists them.
      KINDS = %i[ruby rbs template rigor_config text].freeze

      attr_reader :root

      # The paths of the last {#paths} call that are not valid UTF-8, as binary strings. They are not read: a
      # consumer that needs every file refuses on them.
      attr_reader :undecodable

      def initialize(root)
        @root = File.expand_path(root)
        @undecodable = []
      end

      # Every candidate path relative to the root: regular files only, symlinks and submodule entries left out.
      def paths
        listed, @undecodable = (git_paths || walked_paths).uniq.partition(&:valid_encoding?)
        @undecodable = @undecodable.map(&:b)
        Analysis::Reachability::ProjectFiles.own(listed, @root).select do |rel|
          full = File.join(@root, rel)
          File.file?(full) && !File.symlink?(full)
        end.sort
      end

      # Does `basename` name Ruby source by its extension or by its name alone? `rigor unused` shares this test and
      # {.ruby_shebang?} with the corpus (ADR-136). The walks still differ: the corpus reads dotfiles and git-ignored
      # paths, the unused walk does neither.
      def self.ruby_name?(basename)
        RUBY_EXTENSIONS.include?(File.extname(basename)) || RUBY_BASENAMES.include?(basename)
      end

      # Does `head` (a file's first bytes) open with a Ruby shebang? Only the first line is tested: the regexp runs
      # on that line alone, so a shebang later in the file never counts. A caller that bounds its read must pass
      # only a complete first line (see `rigor unused`'s read_head).
      def self.ruby_shebang?(head)
        first_line = head.byteslice(0, (head.byteindex("\n") || head.bytesize) + 1)
        RUBY_SHEBANG.match?(first_line.b)
      end

      # The kind of `rel`, given its bytes, or nil for a binary file. A Ruby file is Ruby whatever bytes it holds:
      # a raw NUL inside a string literal loads, so the binary test applies to the other kinds only.
      def kind(rel, bytes)
        basename = File.basename(rel)
        extension = File.extname(basename)
        return :ruby if self.class.ruby_name?(basename) || self.class.ruby_shebang?(bytes)
        return nil if binary?(bytes)
        return :rbs if extension == ".rbs"
        return :template if TEMPLATE_EXTENSIONS.include?(extension)
        return :rigor_config if RIGOR_CONFIG_BASENAMES.include?(basename)

        :text
      end

      private

      def binary?(bytes)
        bytes.byteslice(0, BINARY_PROBE_BYTES).to_s.include?("\x00")
      end

      # nil when the root is not inside a git work tree, git cannot run, or the root is itself ignored by the work
      # tree around it (a checkout copied under another repository's `tmp/`), where every file would read as ignored.
      def git_paths
        inside = git("rev-parse", "--is-inside-work-tree")
        return nil unless inside&.strip == "true"
        return nil if git("check-ignore", "-q", ".")

        output = git("ls-files", "-z", "--cached", "--others", "--exclude-standard")
        return nil if output.nil?

        output.b.split("\x00").map { |path| path.force_encoding(Encoding::UTF_8) }
      end

      # The child's stdout when it exits 0, else nil.
      def git(*args)
        output = IO.popen({ "GIT_OPTIONAL_LOCKS" => "0" }, ["git", "-C", @root, *args], err: File::NULL, &:read)
        Process.last_status&.success? ? output : nil
      rescue SystemCallError
        nil
      end

      def walked_paths
        Dir.glob("**/*", File::FNM_DOTMATCH, base: @root).reject do |rel|
          rel == "." || rel.end_with?("/.") || rel == ".git" || rel.start_with?(".git/")
        end
      end
    end
  end
end
