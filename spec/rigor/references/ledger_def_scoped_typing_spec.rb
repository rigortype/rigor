# frozen_string_literal: true

require_relative "../../support/must_not_break_corpus"

# The ledger types a file without entering the `def`s that hold no open call of the name. Its answer must be the one
# a full index gives: the same rows, verdicts, targets and reasons. The full arm drops `skipped_defs:` from the call.
RSpec.describe Rigor::References::Ledger do
  describe "def-scoped typing" do
    let(:projects) { [] }
    let(:skipped) { [] }

    after { projects.each(&:remove) }

    def project(files) = projects.push(ReferencesLedgerProject.new(files)).last

    # The ledger's rows as plain values. `skipped` gathers the names of the `def`s the scoped arm left out.
    def answer(source, name, target, full:)
      allow(Rigor::Inference::ScopeIndexer).to receive(:index).and_wrap_original do |index, root, **options|
        skipped.concat(options.fetch(:skipped_defs).map(&:name)) unless full
        index.call(root, **(full ? options.except(:skipped_defs) : options))
      end
      source.ledger(name, target).rows.map do |row|
        [row.path, row.range, row.shape, row.verdict, row.targets.map(&:to_s), row.reason]
      end
    end

    def both(source, name, target)
      [answer(source, name, target, full: false), answer(source, name, target, full: true)]
    end

    MustNotBreakCorpus.all.each do |fixture|
      it "answers as a full index does on #{fixture.id}" do
        scoped, full = both(ReferencesLedgerProject.at(fixture.dir), *fixture.spec.values_at("name", "target"))

        expect(scoped).to eq(full)
      end
    end

    describe "a file whose rows depend on what the skipped defs say" do
      let(:files) do
        { "item.rb" => "class Item\n  def label = \"item\"\nend\nclass Tag\n  def label = \"tag\"\nend\n",
          "main.rb" => <<~'RUBY' }
            class Shop
              def initialize
                @item = Item.new
              end

              def make = Item.new

              def other
                x = Tag.new
                x
              end

              def by_return = make.label
              def by_other = other.label
              def by_ivar = @item.label

              def outer
                def inner
                  y = Item.new
                  y.label
                end
              end

              def by_default(z = Item.new.label) = z

              def heredoc = String(<<~TEXT)
                #{Tag.new.label}
              TEXT

              Built = Class.new do
                def quiet = Tag.new
                def loud = Item.new.label
              end

              KEPT = Item.new.label
            end

            begin
              def late = raise("no")
              found = Item.new
            rescue StandardError
              found = Tag.new
            end
            found.label
            [Class.new { def unread = 1 }, Item.new.label]
          RUBY
      end

      it "answers as a full index does, bound and foreign rows included" do
        scoped, full = both(project(files), "label", "Item#label")

        expect(scoped).to eq(full)
        expect(scoped.select { |path, *| path == "main.rb" }.map { |row| row[3] }.tally)
          .to include(bound: a_value >= 5, foreign: a_value >= 2)
      end

      it "enters only the defs that hold a call of the name, at any depth, and one whose heredoc holds it" do
        answer(project(files), "label", "Item#label", full: false)

        expect(skipped).to contain_exactly(:initialize, :make, :other, :quiet, :late, :unread)
      end
    end
  end
end
