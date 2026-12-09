# frozen_string_literal: true

# Issue #3597 — an interface member a BUNDLED plugin answers, end to end. `call.argument-type-mismatch` asks
# `call.undefined-method` whether the argument's class lacks each method the parameter's interface requires
# (`CheckRules::UndefinedMethod.reports_call?`). It holds no `Prism::CallNode` for that question, and the
# activerecord plugin's rule body, like most bundled ones, begins `return nil unless call_node.is_a?(Prism::CallNode)`.
# So the body is not run: a `dynamic_return` rule whose gate admits the method on the receiver means "cannot
# tell", and the argument is not reported (`MethodDispatcher.plugin_member_possible?`).
#
# `Post` is declared in `sig/` without `title`, so it is a closed class that lacks the method as far as RBS and
# the source say. The column comes from `db/schema.rb`, which only the plugin reads.

require "spec_helper"
require "fileutils"
require "tmpdir"

unless defined?(ACTIVERECORD_PLUGIN_LIB)
  ACTIVERECORD_PLUGIN_LIB = File.expand_path("../../../plugins/rigor-activerecord/lib", __dir__)
end
$LOAD_PATH.unshift(ACTIVERECORD_PLUGIN_LIB) unless $LOAD_PATH.include?(ACTIVERECORD_PLUGIN_LIB)
require "rigor-activerecord"

RSpec.describe "an interface parameter and a member the activerecord plugin answers (#3597)" do
  before { Rigor::Plugin.unregister! }
  after { Rigor::Plugin.unregister! }

  let(:plugin_class) { Rigor::Plugin::Activerecord }

  let(:files) do
    {
      "app/models/application_record.rb" => "class ApplicationRecord\nend\n",
      "app/models/post.rb" => "class Post < ApplicationRecord\nend\n",
      "db/schema.rb" => <<~SCHEMA,
        ActiveRecord::Schema[8.0].define(version: 2026_05_07_000000) do
          create_table "posts", force: :cascade do |t|
            t.string "title"
          end
        end
      SCHEMA
      "sig/shelf.rbs" => <<~RBS
        interface _Titled
          def title: () -> String?
        end
        interface _Quacker
          def quack: () -> String
        end
        interface _Barker
          def bark: () -> String
        end
        class ApplicationRecord
        end
        class Post < ApplicationRecord
        end
        class Shelf
          def put: (_Titled item) -> void
          def put_either: (_Titled item) -> void
                        | (_Barker item) -> void
          def hear: (_Quacker item) -> void
          def hear_either: (_Quacker item) -> void
                         | (_Barker item) -> void
        end
      RBS
    }
  end

  let(:source) do
    <<~RUBY
      post = Post.new
      shelf = Shelf.new
      shelf.put(post)
      shelf.put_either(post)
      shelf.hear(post)
      shelf.hear_either(post)
    RUBY
  end

  def mismatch_lines(result)
    result.diagnostics.select { |d| d.rule == "call.argument-type-mismatch" }.map(&:line)
  end

  it "is silent for the column reader the plugin answers, with one overload and with two" do
    result = run_plugin(source: source, files: files, signature_paths: ["sig"])
    # Lines 5 and 6 are the control: `quack` is no column, the plugin's gate does not admit it, and the same
    # run reports it. So lines 3 and 4 are silent because of the plugin, not because nothing was checked.
    expect(mismatch_lines(result)).to eq([5, 6])
  end

  it "reports all four without the plugin" do
    lines = Dir.mktmpdir do |dir|
      materialize_files(dir, files)
      File.write(File.join(dir, "demo.rb"), source)
      Dir.chdir(dir) do
        configuration = Rigor::Configuration.new("paths" => ["demo.rb"], "signature_paths" => ["sig"])
        runner = Rigor::Analysis::Runner.new(configuration: configuration, cache_store: nil, collect_stats: false)
        mismatch_lines(guarded_run(runner))
      end
    end
    expect(lines).to eq([3, 4, 5, 6])
  end
end
