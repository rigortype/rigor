# frozen_string_literal: true

require_relative "../../support/must_not_break_corpus"

# The ledger types a file without entering the `def`s that hold no open call of the name. Its answer must be the one
# a full index gives: the same rows, verdicts, targets and reasons. The recursion
# example below holds the one exception. The full arm drops `skipped_defs:` from the call.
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

    it "enters a construct in a value position whose first part is a skipped def" do
      source = project("item.rb" => <<~RUBY)
        class Item; def label = 1; end
        class Tag; def label = 2; end
        class Shop
          def go
            c = Tag.new
            show(def b; end || (c = Item.new; c.label))
            [case when def d; end then (c = Item.new; c.label) end]
          end
        end
      RUBY
      scoped, full = both(source, "label", "Item#label")

      expect(scoped).to eq(full)
      expect(scoped.select { |row| row[2] == :call }.map { |row| row[3] }).to eq(%i[bound bound])
    end

    it "reads a def used as a value as its Symbol, whatever its body calls" do
      source = project("shop.rb" => <<~RUBY)
        class Symbol; def label = 1; end
        class Zed; def size = 3; end
        class Shop
          def make = "str"
          x = def foo = make.size
          x.label
        end
      RUBY

      expect(source.rows("label", "Symbol#label")["shop.rb:6"]).to eq([[:call, :bound, nil]])
    end

    # The one difference the contract allows: the return memo's answer in a recursion cycle depends on which method is
    # asked first (ADR-84 WD6). Flip this when the memo's answer no longer does.
    it "may read a return from a recursion cycle as untyped where a full index types it" do
      source = project("main.rb" => <<~RUBY)
        class Item; def label = 1; end
        class Walk
          def first(n) = collect(n)
          def collect(n)
            info(n)
            Item.new
          end
          def info(n)
            return nil if n.nil?
            collect(n)
          end
          def row(n)
            info(n)
            shape = collect(n)
            shape.label
          end
        end
      RUBY
      scoped, full = both(source, "label", "Item#label")

      expect([scoped, full].map { |rows| rows.last.values_at(3, 5) })
        .to eq([[:unresolved, "site.untyped-receiver"], [:bound, nil]])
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
