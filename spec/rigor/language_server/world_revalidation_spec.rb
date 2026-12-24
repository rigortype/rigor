# frozen_string_literal: true

require "fileutils"
require "tmpdir"
require "rigor/language_server"
require "rigor/configuration"
require "rigor/reflection/definition_sites"

WORLD_REVALIDATION_AR_LIB = File.expand_path("../../../plugins/rigor-activerecord/lib", __dir__)
$LOAD_PATH.unshift(WORLD_REVALIDATION_AR_LIB) unless $LOAD_PATH.include?(WORLD_REVALIDATION_AR_LIB)
require "rigor-activerecord"

# Issue #3634 (ADR-134; falsifier F-4 of #3567) — an edit on disk reaches a position request with no notification
# from the client: no `workspace/didChangeWatchedFiles`, no save round. After each edit the warm server answers what
# a server started after the edit answers, on three reads:
#
# - the hover answer, through the position-index cache (the index was served from the cache before the edit);
# - the direct answer: a scope seeded by `ProjectContext#fold_view_for` and typed with no cache, the route a lister
#   takes for a file that is not an open document;
# - for an edit that moves a definer, `Reflection.method_definers`' targets through the same fold view.
#
# Every edit changes its file's size, so no example depends on a timestamp's resolution. Every directory of the
# fixture is aged an hour and every request's clock runs five seconds ahead (ageing a directory sets its change
# time to now, and a survey trusts no time nearer than a second), so the survey a warm server holds is settled and
# the listing tier is what each edit has to get through: a request with nothing moved reads no directory.
RSpec.describe "LSP world revalidation with no client notification" do
  let(:dir) { File.realpath(Dir.mktmpdir("rigor-lsp-world-")) }
  let(:main_path) { File.join(dir, "lib", "main.rb") }
  let(:main_source) do
    <<~RUBY
      class Main
        def run
          made = Sibling.new.make
          kid = Child.new
          greeted = kid.greet
          built = Factory.new.build
          extra = Factory.new.extra
          user = User.find(1)
          nick = user.nickname
          [made, greeted, built, extra, nick]
        end
      end
    RUBY
  end

  around do |example|
    Dir.chdir(dir) { example.run }
  ensure
    FileUtils.rm_rf(dir)
  end

  before do
    write("lib/alpha.rb", "class Alpha\n  def greet = \"a\"\nend\n\nclass Beta\n  def greet = :b\nend\n")
    # `more` is a configured path no plugin lists, so only the listing of the configured paths sees a file added
    # there: rigor-activerecord lists `lib` and `app/models` itself.
    write("more/sibling.rb", "class Sibling\n  def make = Alpha.new\nend\n")
    write("more/child.rb", "class Child < Alpha\nend\n")
    write("lib/factory.rb", "class Factory\nend\n")
    write("sig/factory.rbs", "class Factory\n  def build: () -> Alpha\nend\n")
    write("app/models/application_record.rb", "class ApplicationRecord\nend\n")
    write("app/models/user.rb", "class User < ApplicationRecord\nend\n")
    write("db/schema.rb", schema("string"))
    write("lib/main.rb", main_source)
    # Subdirectories, and a tree only a plugin lists (rigor-activerecord lists `config`, which is not configured).
    write("more/deep/keep.rb", "class DeepKeep\nend\n")
    write("sig/deep/keep.rbs", "class DeepKeep\nend\n")
    write("config/initializers/keep.rb", "KEEP = 1\n")
    age_directories
    allow(Rigor::Cache::FileDigest).to receive(:now_ns).and_wrap_original do |clock|
      clock.call + 5_000_000_000
    end
  end

  def age_directories(at = Time.now - 3600)
    Dir.glob("**/", base: dir).each { |rel| File.utime(at, at, File.join(dir, rel)) }
  end

  def write(rel, text)
    path = File.join(dir, rel)
    FileUtils.mkdir_p(File.dirname(path))
    File.binwrite(path, text)
  end

  def schema(type)
    <<~SCHEMA
      ActiveRecord::Schema[8.0].define(version: 2026_05_07_000000) do
        create_table "users", force: :cascade do |t|
          t.#{type} "nickname", null: false
        end
      end
    SCHEMA
  end

  def uri_of(rel) = "file://#{File.join(dir, rel)}"

  def configuration(signature_paths = ["sig"])
    Rigor::Configuration.new("paths" => %w[lib app more], "signature_paths" => signature_paths,
                             "plugins" => ["rigor-activerecord"])
  end

  def build_server(config = configuration)
    table = Rigor::LanguageServer::BufferTable.new
    context = Rigor::LanguageServer::ProjectContext.new(configuration: config)
    hover = Rigor::LanguageServer::HoverProvider.new(buffer_table: table, project_context: context)
    server = Rigor::LanguageServer::Server.new(buffer_table: table, project_context: context, log: ->(_) {},
                                               hover_provider: hover)
    server.dispatch("initialize", { capabilities: {} })
    server.dispatch("initialized", {})
    server.dispatch("textDocument/didOpen",
                    { textDocument: { uri: uri_of("lib/main.rb"), languageId: "ruby", version: 1,
                                      text: main_source } })
    server
  end

  def position_of(needle)
    line = main_source.lines.index { |text| text.include?(needle) }
    { line: line, character: main_source.lines[line].index(needle) + 1 }
  end

  def hover_type(server, local)
    answer = server.dispatch("textDocument/hover",
                             { textDocument: { uri: uri_of("lib/main.rb") }, position: position_of("#{local} =") })
    answer && answer[:contents][:value][/^(?:type: +|# (?:Type|Return)\n)(.*)$/, 1]
  end

  # The type of the local's write, typed from a freshly seeded scope with no position-index cache.
  def direct_type(context, local)
    Rigor::LanguageServer::RequestScope.run(context.configuration) do
      scope = context.seeded_scope_for(path: main_path, bytes: main_source)
      root = Prism.parse(main_source, filepath: main_path).value
      index = Rigor::Inference::ScopeIndexer.index(root, default_scope: scope)
      node = find_write(root, local)
      index[node].type_of(node.value).describe
    end
  end

  def find_write(node, name)
    return node if node.is_a?(Prism::LocalVariableWriteNode) && node.name == name

    node.compact_child_nodes.each do |child|
      found = find_write(child, name)
      return found if found
    end
    nil
  end

  def definers(context)
    Rigor::LanguageServer::RequestScope.run(context.configuration) do
      view = context.fold_view_for(path: main_path, bytes: main_source)
      sites = Rigor::Reflection::DefinitionSites.for_fold(view.fold)
      found = Rigor::Reflection.method_definers("Child", :greet, kind: :instance, scope: view.scope, sites: sites)
      "#{found.targets.join(',')} closed=#{found.closed?}"
    end
  end

  # Every answer is a String, so a failure prints answers and never a scope, an index or a token.
  def read(server, local, first)
    context = server.project_context
    row = {}
    %i[hover direct definers].rotate(%i[hover direct definers].index(first)).each do |route|
      row[route] = case route
                   when :hover then hover_type(server, local)
                   when :direct then direct_type(context, local)
                   else definers(context)
                   end
    end
    row
  end

  # A server whose index for `lib/main.rb` is one the position-index cache serves, and its token.
  def warm_server(local)
    server = build_server
    2.times { read(server, local, :hover) }
    [server, server.project_context.world_token]
  end

  edits = {
    "an edit to a sibling's method body" => [:made, ->(spec) { spec.write("more/sibling.rb", <<~RUBY) }],
      class Sibling
        def make = Beta.new
      end
    RUBY
    "a method added to a sibling" => [:greeted, ->(spec) { spec.write("more/child.rb", <<~RUBY) }],
      class Child < Alpha
        def greet = 1
      end
    RUBY
    "a method added in a new file under a configured path" =>
      [:greeted, ->(spec) { spec.write("more/child_more.rb", "class Child\n  def greet = 1\nend\n") }],
    "a method added in a new file in a subdirectory of a configured path" =>
      [:greeted, ->(spec) { spec.write("more/deep/child_more.rb", "class Child\n  def greet = 1\nend\n") }],
    "a method added in a new subdirectory of a configured path" =>
      [:greeted, ->(spec) { spec.write("more/fresh/child_more.rb", "class Child\n  def greet = 1\nend\n") }],
    "a file removed from a configured path" =>
      [:made, ->(spec) { File.delete(File.join(spec.dir, "more/sibling.rb")) }],
    "an edit to a sig/ file" =>
      [:built, ->(spec) { spec.write("sig/factory.rbs", "class Factory\n  def build: () -> Beta\nend\n") }],
    "a new sig/ file" =>
      [:extra, ->(spec) { spec.write("sig/factory_extra.rbs", "class Factory\n  def extra: () -> Beta\nend\n") }],
    "a new sig/ file in a subdirectory" =>
      [:extra, ->(spec) { spec.write("sig/deep/extra.rbs", "class Factory\n  def extra: () -> Beta\nend\n") }],
    "an edit to db/schema.rb, which a plugin read" =>
      [:nick, ->(spec) { spec.write("db/schema.rb", spec.schema("integer")) }]
  }

  edits.each do |label, (local, apply)|
    # The route asked first after the edit is the one that has to notice it: the token read of a cached hover, or
    # the fold view of an uncached typing.
    %i[hover direct].each do |first|
      it "answers as a server started after #{label} does, asked by #{first} first" do
        server, before = warm_server(local)
        baseline = read(server, local, :hover)

        apply.call(self)
        warm = read(server, local, first)

        expect(warm).to eq(read(build_server, local, :hover))
        expect(warm).not_to eq(baseline)
        expect(server.project_context.world_token == before).to be(false)
      end
    end
  end

  def counted(receiver, name)
    calls = 0
    allow(receiver).to receive(name).and_wrap_original do |original, *args, **kwargs, &block|
      calls += 1
      original.call(*args, **kwargs, &block)
    end
    -> { calls }
  end

  # The listing tier (#3661). Each example starts from a settled survey, which the first expectation shows: the
  # request before the change read no directory.
  describe "the listing tier" do
    def rename(from, to) = File.rename(File.join(dir, from), File.join(dir, to))

    def remove(rel) = File.delete(File.join(dir, rel))

    moves = {
      "a file renamed under a configured path" => ->(spec) { spec.rename("more/child.rb", "more/kid.rb") },
      "a file renamed in a subdirectory of a configured path" =>
        ->(spec) { spec.rename("more/deep/keep.rb", "more/deep/kept.rb") },
      "a sig/ file renamed" => ->(spec) { spec.rename("sig/deep/keep.rbs", "sig/deep/kept.rbs") },
      "a sig/ file removed" => ->(spec) { spec.remove("sig/deep/keep.rbs") },
      "a file added in a subdirectory only a plugin lists" =>
        ->(spec) { spec.write("config/initializers/more.rb", "MORE = 1\n") },
      "a file removed from a subdirectory only a plugin lists" =>
        ->(spec) { spec.remove("config/initializers/keep.rb") },
      "a file renamed in a subdirectory only a plugin lists" =>
        ->(spec) { spec.rename("config/initializers/keep.rb", "config/initializers/kept.rb") },
      "an edit to a file only a plugin lists" => ->(spec) { spec.write("config/initializers/keep.rb", "KEEP = 22\n") }
    }

    moves.each do |label, apply|
      it "rebuilds the world after #{label}" do
        server, = warm_server(:nick)
        context = server.project_context
        environment = context.environment
        globs = counted(Dir, :glob)
        hover_type(server, :nick)
        expect(globs.call).to eq(0)

        apply.call(self)
        hover_type(server, :nick)

        expect(context.environment.equal?(environment)).to be(false)
      end
    end

    it "lists again, and keeps the world, when a directory is touched and nothing in it changed" do
      server, before = warm_server(:nick)
      context = server.project_context
      environment = context.environment
      globs = counted(Dir, :glob)

      now = Time.now
      %w[more more/deep sig sig/deep config/initializers].each { |rel| File.utime(now, now, File.join(dir, rel)) }
      hover_type(server, :nick)

      expect(globs.call).to be > 0
      expect(context.environment.equal?(environment)).to be(true)
      expect(context.world_token == before).to be(true)
    end

    it "keeps the world when a file under a configured path is touched and not changed" do
      server, before = warm_server(:nick)
      context = server.project_context
      environment = context.environment
      later = Time.now + 10

      File.utime(later, later, File.join(dir, "more/child.rb"))
      hover_type(server, :nick)

      expect(context.environment.equal?(environment)).to be(true)
      expect(context.world_token == before).to be(true)
    end

    # A filesystem that keeps a directory's times to the second, or to a tick coarser than the clock, does not
    # move them for a second change inside one tick. Simulated here: `more` always answers the tuple it had, with
    # a modification time not earlier than any survey's second, so only the settled rule stands between the new
    # file and a stale answer.
    it "does not trust a survey taken in the second a directory was modified in" do
      frozen = nil
      survey = Rigor::LanguageServer::WorldWatch::TreeSurvey
      allow(survey).to receive(:tuple).and_wrap_original do |original, path|
        tuple = original.call(path)
        next tuple unless path == "more"

        frozen ||= [tuple[0], (Time.now.to_i + 60) * 1_000_000_000, tuple[2]].freeze
      end
      server, = warm_server(:greeted)
      2.times { hover_type(server, :greeted) }

      write("more/child_more.rb", "class Child\n  def greet = 1\nend\n")

      expect(hover_type(server, :greeted)).to eq(hover_type(build_server, :greeted))
      expect(hover_type(server, :greeted)).not_to eq("String")
    end

    it "takes a time as settled only when a whole second lies between its second and the survey's" do
      survey = Rigor::LanguageServer::WorldWatch::TreeSurvey
      second = 1_000_000_000

      expect(survey.settled?(40 * second, 42 * second)).to be(true)
      expect(survey.settled?((40 * second) + 999_999_999, 42 * second)).to be(true)
      expect(survey.settled?(41 * second, (42 * second) + 999_999_999)).to be(false)
      expect(survey.settled?((41 * second) + 999_999_999, 42 * second)).to be(false)
      expect(survey.settled?(42 * second, (42 * second) + 500_000_000)).to be(false)
      expect(survey.settled?(43 * second, 42 * second)).to be(false)
    end

    # A directory whose modification time is old and whose change time is not: what `age_directories` leaves, and
    # what a tool that restores modification times leaves.
    # The clock is pinned to the directory's change time and moves a nanosecond a reading (each request is a run
    # of its own instant), so no wall time decides the example.
    it "does not trust a survey while a directory's change time is within a second of it" do
      changed = File.stat(File.join(dir, "more")).ctime
      expect(File.stat(File.join(dir, "more")).mtime).to be < changed - 3000
      clock = (changed.tv_sec * 1_000_000_000) + changed.tv_nsec
      allow(Rigor::Cache::FileDigest).to receive(:now_ns) { clock += 1 }
      context = Rigor::LanguageServer::ProjectContext.new(configuration: Rigor::Configuration.new("paths" => %w[more]))
      2.times { context.world_token }
      globs = counted(Dir, :glob)

      context.world_token

      expect(globs.call).to be > 0
    end

    # The modification time is put back after the write, so the change time is all that shows it.
    it "sees a file added to a directory whose modification time was restored afterwards" do
      server, = warm_server(:greeted)
      context = server.project_context
      environment = context.environment
      stat = File.stat(File.join(dir, "more"))

      write("more/child_more.rb", "class Child\n  def greet = 1\nend\n")
      File.utime(stat.atime, stat.mtime, File.join(dir, "more"))
      expect(File.stat(File.join(dir, "more")).mtime).to eq(stat.mtime)
      hover_type(server, :greeted)

      expect(context.environment.equal?(environment)).to be(false)
    end

    it "holds a directory's inode, modification time and change time" do
      stat = File.stat(File.join(dir, "more"))
      tuple = Rigor::LanguageServer::WorldWatch::TreeSurvey.tuple(File.join(dir, "more"))
      nanoseconds = ->(time) { (time.tv_sec * 1_000_000_000) + time.tv_nsec }

      expect(tuple).to eq([stat.ino, nanoseconds.call(stat.mtime), nanoseconds.call(stat.ctime)])
    end

    it "does not follow a symlinked directory, so a cycle ends the walk" do
      File.symlink(File.join(dir, "more"), File.join(dir, "more/deep/loop"))
      survey = Rigor::LanguageServer::RequestScope.run(configuration) do
        Rigor::LanguageServer::WorldWatch::TreeSurvey.take("more")
      end

      expect(survey.nil?).to be(false)
      expect(survey.instance_variable_get(:@tuples).keys).to contain_exactly("more", "more/deep")
    end

    # The survey must watch every directory the listing reads: one it missed could gain a file unseen.
    it "surveys every directory a `**/` listing enters" do
      write("more/.hidden/in.rb", "")
      write("elsewhere/linked.rb", "")
      File.symlink(File.join(dir, "elsewhere"), File.join(dir, "more/link"))
      surveyed = Rigor::LanguageServer::RequestScope.run(configuration) do
        Rigor::LanguageServer::WorldWatch::TreeSurvey.take("more").instance_variable_get(:@tuples).keys
      end
      entered = Rigor::RootedGlob.glob("more", "**/*.rb").map { |path| File.dirname(path) }.uniq

      expect(surveyed).to include(*entered)
      expect(surveyed).to include("more", "more/deep")
    end

    # A `:stat` listing row with no file row beside it: the plugin listed the files and read none through its
    # boundary, so only the tuples held with the row see an edit once the tree is surveyed.
    it "sees an edit to a file a plugin listed and did not read, with the tree still" do
      policy = Rigor::Plugin::TrustPolicy.new(allowed_read_roots: [dir])
      boundary = Rigor::Plugin::IoBoundary.new(policy: policy, plugin_id: "demo")
      row = Rigor::Cache::Descriptor::GlobEntry.compute(root: File.join(dir, "config"), pattern: "**/*.rb")
      boundary.replay(Rigor::Cache::Descriptor.new(globs: [row]))
      plugin = Object.new.tap { |fake| fake.instance_variable_set(:@io_boundary, boundary) }
      scan = Struct.new(:plugin_registry).new(Struct.new(:plugins).new([plugin]))
      watch = Rigor::LanguageServer::WorldWatch.new
      fresh = -> { watch.inputs_fresh?(configuration, nil, nil, nil, scan) }

      expect(fresh.call).to be(true)
      globs = counted(Dir, :glob)
      expect(fresh.call).to be(true)
      expect(globs.call).to eq(0)

      write("config/initializers/keep.rb", "KEEP = 22\n")

      expect(fresh.call).to be(false)
    end

    # #1586 — a row's signature holds tuples and no bytes. A listed file with a whole-second mtime is believed only
    # once a whole second lies between its times and the instant the scan's build started. The mtime set here is
    # old and the change time is the utime's own, so the change time alone keeps it unsettled.
    %w[*.rb **/*.rb].each do |pattern|
      it "believes a listing row over #{pattern} once a listed whole-second file is settled against the scan" do
        write("config/initializers/coarse.rb", "COARSE = 1\n")
        whole = Time.at(Time.now.to_i - 60)
        File.utime(whole, whole, File.join(dir, "config/initializers/coarse.rb"))
        policy = Rigor::Plugin::TrustPolicy.new(allowed_read_roots: [dir])
        boundary = Rigor::Plugin::IoBoundary.new(policy: policy, plugin_id: "demo")
        row = Rigor::Cache::Descriptor::GlobEntry.compute(root: File.join(dir, "config/initializers"), pattern: pattern)
        boundary.replay(Rigor::Cache::Descriptor.new(globs: [row]))
        plugin = Object.new.tap { |fake| fake.instance_variable_set(:@io_boundary, boundary) }
        scan = Struct.new(:plugin_registry).new(Struct.new(:plugins).new([plugin]))
        watch = Rigor::LanguageServer::WorldWatch.new
        now = Process.clock_gettime(Process::CLOCK_REALTIME, :nanosecond)
        fresh = ->(scanned_at) { watch.inputs_fresh?(configuration, nil, nil, nil, scan, scanned_at) }

        expect([fresh.call(now + 10_000_000_000), fresh.call(now)]).to eq([true, false])
      end
    end

    # What a `*.rb` listing row over one file with a whole-second mtime is answered for a scan that started at
    # `scanned_at`, the change time being the utime's own.
    def listing_believed?(mtime:, scanned_at:, settings: configuration)
      write("config/initializers/coarse.rb", "COARSE = 1\n")
      File.utime(mtime, mtime, File.join(dir, "config/initializers/coarse.rb"))
      row = Rigor::Cache::FileDigest.with_run(strict: settings.cache_validation_strict?) do
        Rigor::Cache::Descriptor::GlobEntry.compute(root: File.join(dir, "config/initializers"), pattern: "*.rb")
      end
      policy = Rigor::Plugin::TrustPolicy.new(allowed_read_roots: [dir])
      boundary = Rigor::Plugin::IoBoundary.new(policy: policy, plugin_id: "demo")
      boundary.replay(Rigor::Cache::Descriptor.new(globs: [row]))
      plugin = Object.new.tap { |fake| fake.instance_variable_set(:@io_boundary, boundary) }
      scan = Struct.new(:plugin_registry).new(Struct.new(:plugins).new([plugin]))
      Rigor::LanguageServer::WorldWatch.new.inputs_fresh?(settings, nil, nil, nil, scan, scanned_at)
    end

    def nanoseconds_from_now(seconds)
      Process.clock_gettime(Process::CLOCK_REALTIME, :nanosecond) + (seconds * (10**9))
    end

    # The change time is settled for a scan ten seconds from now; the mtime, nine seconds from now, is not.
    it "does not believe a listing row while the mtime is not settled, the change time being so" do
      expect(listing_believed?(mtime: Time.at(Time.now.to_i + 9), scanned_at: nanoseconds_from_now(10))).to be(false)
    end

    # A date in the future never settles against any scan, so the change time decides.
    it "believes a listing row over a future-dated file once the change time is settled" do
      mtime = Time.at(Time.now.to_i + 86_400)

      expect(listing_believed?(mtime: mtime, scanned_at: nanoseconds_from_now(10))).to be(true)
      expect(listing_believed?(mtime: mtime, scanned_at: nanoseconds_from_now(0))).to be(false)
    end

    # Under digest validation the row's signature holds the bytes, so no time is asked about.
    it "asks no time of a listing row under cache.validation: digest" do
      strict = Rigor::Configuration.new("paths" => %w[more], "cache" => { "validation" => "digest" })

      expect(listing_believed?(mtime: Time.at(Time.now.to_i), scanned_at: nanoseconds_from_now(0),
                               settings: strict)).to be(true)
    end

    # A configured path that does not exist has no directory to survey; what is held is that it is absent.
    it "rebuilds the world when a configured path that did not exist appears" do
      later = Rigor::Configuration.new("paths" => %w[more later])
      context = Rigor::LanguageServer::ProjectContext.new(configuration: later)
      2.times { context.world_token }
      environment = context.environment
      globs = counted(Dir, :glob)
      context.world_token
      expect(globs.call).to eq(0)

      write("later/added.rb", "class Added\nend\n")
      context.world_token

      expect(context.environment.equal?(environment)).to be(false)
    end

    it "trusts no survey under cache.validation: digest" do
      strict = Rigor::Configuration.new("paths" => %w[more], "cache" => { "validation" => "digest" })
      context = Rigor::LanguageServer::ProjectContext.new(configuration: strict)
      2.times { context.world_token }
      globs = counted(Dir, :glob)

      context.world_token

      expect(globs.call).to be > 0
    end
  end

  # PR #3661 review M1 — a signature file two roots reach is listed once, so the listing matches the records, which
  # are keyed by path. Listed twice, it never did, and every request rebuilt the world.
  [%w[sig sig/deep], %w[sig sig], %w[sig ./sig], %w[sig sig/factory.rbs]].each do |roots|
    it "keeps one environment over idle requests when the signature roots are #{roots.join(' and ')}" do
      server = build_server(configuration(roots))
      context = server.project_context
      hover_type(server, :nick)
      environment = context.environment
      builds = counted(Rigor::Inference::ScopeIndexer, :index)

      3.times { hover_type(server, :nick) }

      expect(context.environment.equal?(environment)).to be(true)
      expect(builds.call).to eq(0)
    end
  end

  it "lists a signature file once, under its first spelling, however many roots reach it" do
    listed = Rigor::LanguageServer::WorldWatch.signature_files(configuration(%w[sig ./sig sig/deep sig/factory.rbs]))

    expect(listed).to contain_exactly("sig/factory.rbs", "sig/deep/keep.rbs")
  end

  # PR #3661 delta review S1 — the record is kept under the spelled path, which the loader reads. Under the real
  # path it would go on describing the old target of a symlink in the chain, and no directory the survey holds
  # moves when `cur` is retargeted.
  %i[hover direct].each do |first|
    it "answers as a server started after a symlink on a sig/ path is retargeted does, asked by #{first} first" do
      write("shared/v1/extra.rbs", "class Factory\n  def extra: () -> Alpha\nend\n")
      write("shared/v2/extra.rbs", "class Factory\n  def extra: () -> Beta\nend\n")
      File.symlink("v1", File.join(dir, "shared/cur"))
      File.symlink(File.join(dir, "shared/cur/extra.rbs"), File.join(dir, "sig/extra.rbs"))
      age_directories
      server, before = warm_server(:extra)
      context = server.project_context
      environment = context.environment
      baseline = read(server, :extra, :hover)

      File.delete(File.join(dir, "shared/cur"))
      File.symlink("v2", File.join(dir, "shared/cur"))
      warm = read(server, :extra, first)

      expect(warm).to eq(read(build_server, :extra, :hover))
      expect(warm).not_to eq(baseline)
      expect(context.environment.equal?(environment)).to be(false)
      expect(context.world_token == before).to be(false)
    end
  end

  # PR #3661 review m3 — two threads can each build an environment. The records are believed only for the
  # environment they were published with; beside another one they are an input that moved.
  it "does not believe signature records published with another environment" do
    watch = Rigor::LanguageServer::WorldWatch.new
    records = Rigor::LanguageServer::WorldWatch.signature_records(configuration)
    won = Object.new
    lost = Object.new

    expect(watch.inputs_fresh?(configuration, nil, won, [won, records].freeze, nil)).to be(true)
    expect(watch.inputs_fresh?(configuration, nil, won, [lost, records].freeze, nil)).to be(false)
    expect(watch.inputs_fresh?(configuration, nil, nil, [lost, records].freeze, nil)).to be(true)
  end

  it "keeps the world, and serves the index, when nothing on disk moved" do
    server, before = warm_server(:nick)
    context = server.project_context
    environment = context.environment
    builds = counted(Rigor::Inference::ScopeIndexer, :index)

    hover_type(server, :nick)

    expect(builds.call).to eq(0)
    expect(context.environment.equal?(environment)).to be(true)
    expect(context.world_token == before).to be(true)
  end

  # A moved stat tuple over the same bytes is not a moved input: the digest is the authority (ADR-87).
  it "keeps the world when a signature file and a plugin's input are touched and not changed" do
    server, before = warm_server(:nick)
    context = server.project_context
    environment = context.environment
    later = Time.now + 10

    %w[sig/factory.rbs db/schema.rb].each { |rel| File.utime(later, later, File.join(dir, rel)) }
    hover_type(server, :nick)

    expect(context.environment.equal?(environment)).to be(true)
    expect(context.world_token == before).to be(true)
  end

  # The listings and the stats are a request's, not a read's: a request that reads the token and then builds an
  # index asks once.
  it "revalidates once per request" do
    server, = warm_server(:nick)
    asked = counted(Rigor::Analysis::Runner::DependencyRows, :plugin_boundary_rows)

    hover_type(server, :nick)
    expect(asked.call).to eq(1)

    write("more/sibling.rb", "class Sibling\n  def make = Beta.new\nend\n")
    builds = counted(Rigor::Inference::ScopeIndexer, :index)
    hover_type(server, :nick)

    expect(builds.call).to eq(1)
    expect(asked.call).to eq(2)
  end

  # A reset drops the whole world, so the request that notices an edit pays one rebuild and the next one none.
  it "rebuilds once for an edit, and serves the request after it from the cache" do
    server, = warm_server(:nick)
    write("db/schema.rb", schema("integer"))
    hover_type(server, :nick)
    context = server.project_context
    environment = context.environment
    builds = counted(Rigor::Inference::ScopeIndexer, :index)

    expect(hover_type(server, :nick)).to eq("Integer")
    expect(builds.call).to eq(0)
    expect(context.environment.equal?(environment)).to be(true)
  end
end
