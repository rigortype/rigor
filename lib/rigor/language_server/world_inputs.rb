# frozen_string_literal: true

require_relative "../cache/descriptor"
require_relative "../cache/file_digest"
require_relative "../rooted_glob"
require_relative "../environment"
require_relative "../analysis/path_expansion"
require_relative "../analysis/runner/dependency_rows"

module Rigor
  module LanguageServer
    class WorldWatch
      # Issue #3634 — the directories under one root, as they stood when a listing of the root was taken: the cheap
      # tier of a listing. A directory's modification time moves when an entry is added to it, removed from it or
      # renamed in it, so while every directory surveyed still has the tuple it had, the names under the root are
      # the ones the listing saw, and the listing need not be taken again. The survey says nothing about a file's
      # bytes: an edit moves no directory, and the holder validates the files it listed by their own stat.
      #
      # A survey is trusted only once it is settled: every directory's modification time and change time lie at
      # least one whole second before the second the survey was taken in. A directory changed nearer the survey
      # than that may be changed again without moving a timestamp the filesystem keeps to the second, to two
      # seconds (FAT) or to a coarser tick than the clock (ADR-87, #1586), so such a survey answers "moved" and the
      # holder lists again. The change time is held to the same rule because a tool that restores a directory's
      # modification time after writing into it leaves only the change time to show the write.
      # `cache.validation: digest` trusts no survey.
      #
      # The walk is the one `Dir.glob`'s `**/` makes: hidden directories and symlinked directories below the root
      # are not entered. Each directory is stat-ed before its children are read, so a directory created during the
      # walk is either walked or leaves its parent's tuple behind the parent's current one.
      class TreeSurvey
        NANOSECONDS = 1_000_000_000
        private_constant :NANOSECONDS

        # The survey of `root` as it is now; nil when a directory vanished under the walk. Taken BEFORE the listing
        # it stands for, inside a {Cache::FileDigest} run, whose recording instant is the survey's.
        def self.take(root)
          kind = Cache::Descriptor::FileEntry.kind_of(root)
          tuples = {}
          walk(root.to_s, tuples) if kind == Cache::Descriptor::FileEntry::KIND_DIRECTORY
          new(root.to_s, kind, tuples.freeze, Cache::FileDigest.recording_instant_ns)
        rescue SystemCallError
          nil
        end

        def self.walk(root, tuples)
          pending = [root]
          until pending.empty?
            dir = pending.pop
            tuples[dir] = tuple(dir)
            Dir.glob("*/", base: dir).each do |name|
              child = File.join(dir, name.delete_suffix("/"))
              pending << child unless File.symlink?(child)
            end
          end
        end
        private_class_method :walk

        # `[inode, mtime_ns, ctime_ns]` of a directory, from the run's stat of it.
        def self.tuple(dir)
          stat = Cache::FileDigest.validation_stat(dir)
          [stat.ino, Cache::FileDigest.ns_of(stat.mtime), Cache::FileDigest.ns_of(stat.ctime)].freeze
        end

        # Whether a directory time `time_ns` (its modification or its change) can be trusted by a survey taken at
        # `instant_ns`: only when a whole second lies between its second and the survey's.
        def self.settled?(time_ns, instant_ns)
          (time_ns / NANOSECONDS) + 1 < instant_ns / NANOSECONDS
        end

        def initialize(root, kind, tuples, instant)
          @root = root
          @kind = kind
          @tuples = tuples
          @instant = instant
          freeze
        end

        # Whether no entry was added, removed or renamed under the root since the survey: the root is the kind of
        # thing it was, and every directory surveyed is settled and has the tuple it had.
        def still?
          return false if Cache::FileDigest.strict_validation?
          return false unless Cache::Descriptor::FileEntry.kind_of(@root) == @kind

          @tuples.all? do |dir, tuple|
            self.class.settled?(tuple[1], @instant) && self.class.settled?(tuple[2], @instant) &&
              self.class.tuple(dir) == tuple
          end
        rescue SystemCallError
          false
        end
      end

      # Issue #3634 (ADR-134, the F-4 falsifier of #3567) — answers whether the inputs of a built world that no
      # token member carries are the ones on disk now, and keeps what makes the answer cheap between requests: a
      # {TreeSurvey} per listing it took, the stat records of the signature files, and the stat tuples of the files
      # a plugin listed. Like the rest of {WorldWatch} it belongs to the dispatch thread.
      #
      # Every shortcut is a reason not to list again, never a reason not to look: with the surveys still, a request
      # stats each surveyed directory, each signature file and each file a plugin read or listed, and reads no
      # directory.
      class Inputs
        # A plugin's listing row with what was held when it last validated in full: the surveyed tree, and for a
        # `:stat` row the stat tuple of each file listed.
        HeldGlob = Struct.new(:survey, :files)
        private_constant :HeldGlob

        def initialize
          @asked_at = nil
          @paths = nil
          @signatures = nil
          @globs = {}
        end

        # Each argument but the configuration is the part of the world as it is held, nil for a part not built
        # yet, which is not checked: it will read the files as they are.
        #
        # - `paths`, the configured files as they were listed: a file added under a configured path, or removed
        #   from one, is seen.
        # - `environment` and `signatures`: the environment, and the pair of an environment and the records of
        #   the project's signature files taken before it was built ({WorldWatch.signature_records}): edited, added
        #   or removed. The pair is installed with its environment ({WorldEpoch}) and is only believed for the
        #   environment it names; a pair that names another one is an input that moved.
        # - `project_scan`, for every file a loaded plugin read, probed or listed through its
        #   {Plugin::IoBoundary}: the boundaries' own rows, validated as `rigor check` validates them
        #   ({Cache::Descriptor#fresh?}), except where a whole-second mtime leaves a stat tuple unable to say the
        #   bytes are unmoved (#1586): a file row is then hashed, and a `:stat` listing row is not believed while a
        #   file it lists is that recent against `scanned_at`, the instant the scan's build started.
        #
        # It is asked once per {Cache::FileDigest} run, under the run's premise that the filesystem is stable: a
        # second question in the same run answers true without looking. Outside a run it opens one.
        def fresh?(configuration, paths, environment, signatures, project_scan, scanned_at = nil)
          unless Cache::FileDigest.run?
            return Cache::FileDigest.with_run(strict: configuration.cache_validation_strict?) do
              fresh?(configuration, paths, environment, signatures, project_scan, scanned_at)
            end
          end

          instant = Cache::FileDigest.recording_instant_ns
          return true if @asked_at == instant

          @asked_at = instant
          return false if paths && !paths_listed?(configuration, paths)
          return false if environment && !environment_signatures_fresh?(configuration, environment, signatures)

          plugins = project_scan&.plugin_registry&.plugins
          plugins.nil? || plugin_rows_fresh?(plugins, scanned_at)
        end

        private

        # The configured files as last compared with their listing, and the survey of each configured path taken
        # before that listing.
        HeldPaths = Struct.new(:configuration, :paths, :surveys)
        # The signature files of one `records`: the watch's own copy of the records, the digests it started from,
        # and, once a listing agreed, the configuration and surveys it was taken under.
        HeldSignatures = Struct.new(:records, :watch, :digests, :configuration, :surveys, :listing)
        private_constant :HeldPaths, :HeldSignatures

        def surveys_of(roots) = roots.map { |root| TreeSurvey.take(root) }

        # The configured files are listed again unless the listing held is the one already compared, under this
        # configuration, and no directory under a configured path moved.
        def paths_listed?(configuration, paths)
          held = @paths
          return true if held && held.configuration.equal?(configuration) && held.paths.equal?(paths) &&
                         held.surveys.all?(&:still?)

          surveys = surveys_of(Array(configuration.paths))
          listed = paths == Analysis::PathExpansion.configured_files(configuration)
          @paths = (HeldPaths.new(configuration, paths, surveys) if listed && surveys.all?)
          listed
        end

        def environment_signatures_fresh?(configuration, environment, signatures)
          built, records = signatures
          built.equal?(environment) && signatures_fresh?(configuration, records)
        end

        # Whether the signature files an environment was built from are the ones on disk now: the files listed now
        # are the ones `records` holds, and every file still has the bytes its record names. `records` is compared
        # by identity, and the watch revalidates its own copy, so a settled file costs one `File::Stat`. The roots
        # are listed again unless no directory under one moved since a listing that agreed. Once the files moved,
        # the watch never answers the digests it started from again, so a `records` that went stale stays stale.
        def signatures_fresh?(configuration, records)
          held = @signatures
          unless held && held.records.equal?(records)
            watch = Records.new(records)
            held = @signatures = HeldSignatures.new(records, watch, watch.digests)
          end
          tracked = held.listing && held.configuration.equal?(configuration) && held.surveys.all?(&:still?)
          surveys = tracked ? held.surveys : surveys_of(signature_roots(configuration))
          listing = tracked ? held.listing : WorldWatch.signature_files(configuration)
          fresh = held.watch.digests_at(listing).equal?(held.digests)
          keep = fresh && surveys.all?
          held.configuration, held.surveys, held.listing = keep ? [configuration, surveys, listing] : nil
          fresh
        end

        def signature_roots(configuration)
          Environment.project_signature_root_candidates(configuration.signature_paths).map(&:to_s)
        end

        # Plugins read the same files and list the same directories as one another, so each distinct row is
        # validated once.
        def plugin_rows_fresh?(plugins, scanned_at)
          rows = Analysis::Runner::DependencyRows.plugin_boundary_rows(plugins)
          globs = rows.globs.uniq
          @globs = @globs.slice(*globs)
          file_rows_fresh?(rows.files.uniq) && globs.all? { |entry| glob_fresh?(entry, scanned_at) }
        end

        # A `:stat` row recorded with a whole-second mtime is compared by its bytes: {Cache::Descriptor#fresh?}
        # trusts its tuple, which a same-size rewrite in that second leaves unmoved (#1586).
        def file_rows_fresh?(files)
          coarse, rest = files.partition do |row|
            row.comparator == :stat && Cache::FileDigest.packed_whole_second?(row.value)
          end
          Cache::Descriptor.new(files: rest).fresh? && coarse.all? { |row| same_bytes?(row) }
        end

        def same_bytes?(row)
          Cache::FileDigest.hexdigest(row.path) == Cache::FileDigest.content_digest(row.value)
        rescue SystemCallError
          false
        end

        # A row that lists a whole tree (`**/` and one name pattern) is validated in full the first time, and after
        # that only when a directory under its root moved. In between, a `:names` or `:kinds` row is fresh while
        # the tree is still, and a `:stat` row while each file it listed also has the stat tuple it had. Any other
        # row is validated in full every time.
        #
        # A `:stat` row's signature holds tuples and no bytes, so it cannot show whether a file whose whole-second
        # mtime is not yet settled against `scanned_at` was rewritten after a plugin read it: the row is then not
        # believed, and the world is built again. A settled one cannot have been (a later write moves it), so a tree
        # of old whole-second files (an unpacked archive, a package store) is not rebuilt for.
        def glob_fresh?(entry, scanned_at)
          unless whole_tree?(entry.pattern)
            return Cache::Descriptor::GlobEntry.fresh?(entry) && tuples_trusted?(row_tuples(entry), scanned_at)
          end

          held = @globs[entry]
          return files_still?(held.files) && tuples_trusted?(held.files, scanned_at) if held&.survey&.still?

          survey = TreeSurvey.take(entry.root)
          # Taken before the row is validated: a file written in between fails the validation, so tuples kept
          # after a fresh answer are the ones the row's signature was computed from.
          files = row_tuples(entry)
          fresh = Cache::Descriptor::GlobEntry.fresh?(entry) && tuples_trusted?(files, scanned_at)
          fresh && survey ? @globs[entry] = HeldGlob.new(survey, files) : @globs.delete(entry)
          fresh
        end

        def row_tuples(entry) = entry.mode == :stat ? file_tuples(entry) : {}

        def tuples_trusted?(tuples, scanned_at)
          return true if Cache::FileDigest.strict_validation?

          tuples.each_value.all? do |(_size, mtime, ctime, _inode)|
            next true unless Cache::FileDigest.whole_second?(mtime)
            next false if scanned_at.nil? || !TreeSurvey.settled?(ctime, scanned_at)

            # An mtime later than the scan's start was set ahead (an archive, a `utime`) and settles against no scan
            # until the clock passes it. A later write moves it to now, and the settled change time says none came.
            mtime > scanned_at || TreeSurvey.settled?(mtime, scanned_at)
          end
        end

        def whole_tree?(pattern)
          pattern.start_with?("**/") && !pattern.delete_prefix("**/").include?("/")
        end

        # `[size, mtime_ns, ctime_ns, inode]` of each regular file the row lists: the fields its signature reads.
        def file_tuples(entry)
          RootedGlob.glob(entry.root, entry.pattern).each_with_object({}) do |path, tuples|
            tuple = file_tuple(path)
            tuples[path] = tuple if tuple
          end
        end

        def file_tuple(path)
          stat = Cache::FileDigest.validation_stat(path)
          return nil unless stat.file?

          [stat.size, Cache::FileDigest.ns_of(stat.mtime), Cache::FileDigest.ns_of(stat.ctime), stat.ino]
        rescue SystemCallError
          nil
        end

        def files_still?(files)
          files.all? { |path, tuple| file_tuple(path) == tuple }
        end
      end
    end
  end
end
