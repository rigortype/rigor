# frozen_string_literal: true

require "yaml"

module DispatchAnswerCensus
  # `--classify`: the census gate of ADR-140's answer-changing slices (#3790). The header of
  # `tool/dispatch_answer_census.rb` says what the run prints; this module holds the child's cell of a call context and
  # the parent's pure classification, so the spec drives both.
  #
  # ## Rows
  #
  # Under `--classify` the child writes a second log beside the census: one row per logged answer,
  # `entry \t location \t method \t cell \t answer`. A row's site is its entry, location and method, never its cell,
  # so a call and a call on its receiver chain (`a.b` inside `a.b * c`), which share a start position, are two sites,
  # and one site logged in two cells is still one site. A node-less dispatch takes the location of the innermost node
  # the engine was typing (`Log.outer`): the call `UserClassFallback` re-dispatches, an operator write (`x += y`,
  # `@a *= y`, `h[k] += y`), `map(&:sym)`'s per-element call; the class-wide ivar pre-pass's `@x op= v` is keyed
  # `path#ivar-seed Class @x`. A row with no location at all is cell `unanchored/` followed by its reading (below); one
  # that resolves to a core multi-overload method fails the run, for its change could not be told from the rest of its
  # file's unanchored rows. A row whose entry takes no call context (`def_declaration`, a side-table writer) is cell
  # `none`, method `-`. Neither is in a rate.
  #
  # ## Cells
  #
  # A context's cell is `receiver/arguments/overloads`, one per receiver member (a union or intersection receiver is
  # read member by member, and a site whose members or evaluations disagree is counted in each of its cells):
  #
  # - receiver: `core` when the method the member resolves to (`RbsLoader#instance_method` or `#singleton_method` on
  #   the class `ReceiverProjection.receiver_descriptor` names) has a definition the `rbs` gem's `core/` or `stdlib/`
  #   writes (`RbsLoader#declared_outside_core_stdlib?` is false); `project` when every definition is outside them;
  #   `unresolved` when no class or no definition is found;
  # - arguments: `imprecise` when a positional argument is `Dynamic[...]` or `untyped` at its top, else `precise`;
  # - overloads: `multi` when that definition has two or more method types, else `single`.
  #
  # ## Classes
  #
  # A site changed when its set of answers differs. It is reported in each cell the base run logged it in (the head
  # run's, for a site new at head), so an answer that turns gradual because its argument did is one LOSS in its base
  # cell. It is classed on the set difference, removed (base only) against added (head only); when one side removed or
  # added nothing, that side's whole set stands in, and an empty set reads as `nil`. Each answer is precise, imprecise
  # or bottom ({.answer_kind}).
  #
  # - FIX: an adjudication with verdict `fix` matches the site (below).
  # - LOSS: a precise answer was replaced by an imprecise one; or, for a block entry ({BLOCK_ENTRIES}), some position
  #   of a removed answer (a parameter, a `BlockSignature` field or a field's element) went from precise to imprecise
  #   or missing in an added one, whatever the other positions did.
  # - GAIN: otherwise, an imprecise answer was replaced by a precise one.
  # - SHIFT: anything else: precise to a different precise answer, or a pair involving `bot`.
  #
  # ## Adjudications (`--adjudications FILE`)
  #
  # YAML, `adjudications:` a list of `{ corpus:, site:, cell:, head:, verdict:, reason: }`. `site` is `entry location
  # method`, `head` the site's whole head answer set (sorted), `verdict` `fix` (the base answer is wrong: the class
  # becomes FIX) or `accept` (a reviewed change kept in its class: a known loss, a SHIFT or GAIN in a `core` cell). An
  # entry matches only on the same corpus, site, cell and head answers, so a FIX whose head answer drifts is
  # unadjudicated again; an entry that matches nothing is stale and fails the run.
  #
  # ## The rate
  #
  # Per receiver/argument cell: the unadjudicated LOSS sites of entry `try_dispatch` whose cell is `multi`, divided by
  # the distinct `try_dispatch` sites of that cell and `multi` the base run logged, as a percentage. A rate above
  # {RATE_LIMIT} in a `precise` cell is ADR-140's precise-argument falsifier: it is marked, and it fails the run.
  # Block-probe and other entries are counted per cell beside it and are in no rate. In a `core` cell, every
  # unadjudicated SHIFT or GAIN is counted as needing adjudication: a wrong SHIFT there is ADR-140's other falsifier.
  module Classify
    SITE_CLASSES = %w[FIX LOSS SHIFT GAIN].freeze
    RECEIVERS = %w[core project unresolved].freeze
    ARGUMENTS = %w[precise imprecise].freeze
    # Receiver/argument cells, then the two cells no rate reads.
    CELLS = (RECEIVERS.product(ARGUMENTS).map { |pair| pair.join("/") } + %w[none unanchored]).freeze
    RATE_ENTRY = "try_dispatch"
    # ADR-140's precise-argument LOSS falsifier, in percent.
    RATE_LIMIT = 0.2
    VERDICTS = %w[fix accept].freeze
    # The entries whose answer is a block's parameters, classed position by position as well as whole.
    BLOCK_ENTRIES = %w[block_param_types block_param_types(signature) block_signature].freeze
    # The cell of an unanchored row that resolves to a core multi-overload method, whatever its arguments.
    UNANCHORED_CORE_MULTI = %r{\Aunanchored/core/[a-z]+/multi\z}
    # A positional argument gradual at its top, by its verbose description.
    IMPRECISE_ARGUMENT = /\A(?:Dynamic\[|untyped\z)/
    GRADUAL_TOP = /\AT\((?:Dynamic\[.*|untyped)\)\z/m
    # Set in a `--measure` child's environment when the run classifies.
    ENV_KEY = "RIGOR_DISPATCH_CENSUS_CELLS"

    # One changed site.
    Change = Data.define(:klass, :entry, :site, :cell, :removed, :added, :head, :adjudication) do
      def group = cell.start_with?("unanchored") ? "unanchored" : cell.sub(%r{/(?:multi|single)\z}, "")
      def multi? = cell.end_with?("/multi")
      def adjudicated? = !adjudication.nil?
    end

    module_function

    # ---- the child ----

    # The environment a `--measure` child runs under.
    def child_env(coverage_targets, cells)
      env = {}
      env[COVERAGE_ENV] = coverage_targets.join(",") if coverage_targets
      env[ENV_KEY] = "1" if cells
      env
    end

    # The cells of one call context, one per distinct receiver-member reading.
    def cells_of(context)
      args = Array(context.args).any? { |arg| imprecise_argument?(arg) } ? "imprecise" : "precise"
      loader = context.environment&.rbs_loader
      receiver_members(context.receiver).map do |member|
        owner, overloads = method_reading(loader, member, context.method_name)
        "#{owner}/#{args}/#{overloads}"
      end.uniq
    end

    def imprecise_argument?(arg) = IMPRECISE_ARGUMENT.match?(arg.describe(:verbose))

    def receiver_members(type)
      case type
      when Rigor::Type::Union, Rigor::Type::Intersection then type.members.flat_map { |member| receiver_members(member) }
      else [type]
      end
    end

    # `[owner, overloads]` for the method a receiver member resolves to.
    def method_reading(loader, type, method_name)
      descriptor = type && Rigor::Inference::MethodDispatcher::RbsDispatch::ReceiverProjection.receiver_descriptor(type)
      return %w[unresolved single] if loader.nil? || descriptor.nil?

      class_name, kind, = descriptor
      definition = if kind == :singleton
                     loader.singleton_method(class_name: class_name, method_name: method_name)
                   else
                     loader.instance_method(class_name: class_name, method_name: method_name)
                   end
      return %w[unresolved single] if definition.nil?

      owner = loader.declared_outside_core_stdlib?(definition) ? "project" : "core"
      [owner, definition.method_types.size > 1 ? "multi" : "single"]
    end

    # ---- the parent ----

    # `:precise`, `:imprecise` or `:bottom`: a decline (`nil`), an empty binding (`[]`) and a type gradual at its top
    # are imprecise, and so is a binding every parameter of which is; `bot` is neither; a `Dynamic` nested in a type
    # (`T(Array[Dynamic[top]])`) is precise.
    def answer_kind(answer)
      return :imprecise if %w[nil []].include?(answer) || GRADUAL_TOP.match?(answer)
      return :bottom if answer == "T(bot)"

      if answer.start_with?("[") && answer.end_with?("]") && top_level_elements(answer[1..-2]).all? do |element|
        answer_kind(element) == :imprecise
      end
        return :imprecise
      end

      :precise
    end

    # The comma-separated elements of a dumped Array or Data, split at depth zero.
    def top_level_elements(text)
      return [] if text.strip.empty?

      depth = 0
      start = 0
      elements = []
      text.each_char.with_index do |char, index|
        depth += 1 if "([{".include?(char)
        depth -= 1 if ")]}".include?(char)
        next unless char == "," && depth.zero?

        elements << text[start...index].strip
        start = index + 1
      end
      elements << text[start..].strip
    end

    # A block entry's answer by position: a binding's parameters by index (`"0"`, `"1"`), a `BlockSignature`'s
    # fields by name, a list field's elements by name and index (`"required.0"`). Nil for any other answer (a
    # decline).
    def positions(answer)
      if answer.start_with?("[") && answer.end_with?("]")
        top_level_elements(answer[1..-2]).each_with_index.to_h { |element, index| [index.to_s, element] }
      elsif answer.start_with?("{") && answer.end_with?("}")
        top_level_elements(answer[1..-2]).each_with_object({}) do |field, found|
          name, value = field.split(": ", 2)
          nested = positions(value.to_s)
          if value.to_s.start_with?("[") && nested
            nested.each { |index, element| found["#{name}.#{index}"] = element }
          else
            found[name] = value
          end
        end
      end
    end

    # Whether some position of `from` that is precise is imprecise or missing in `to`.
    def position_loss?(from, to)
      old = positions(from)
      new = positions(to)
      return false if old.nil? || new.nil?

      old.any? do |position, element|
        answer_kind(element) == :precise && (!new.key?(position) || answer_kind(new[position]) == :imprecise)
      end
    end

    # LOSS before GAIN: a pair that loses one answer and gains another is a LOSS. A block entry is also a LOSS when
    # one of its positions loses, though its other positions keep it precise as a whole.
    def change_class(entry, before, after, removed, added)
      from = removed.empty? ? before : removed
      to = added.empty? ? after : added
      from_kinds = kinds(from)
      to_kinds = kinds(to)
      return "LOSS" if from_kinds.include?(:precise) && to_kinds.include?(:imprecise)
      return "LOSS" if BLOCK_ENTRIES.include?(entry) && from.product(to).any? { |old, new| position_loss?(old, new) }
      return "GAIN" if from_kinds.include?(:imprecise) && to_kinds.include?(:precise)

      "SHIFT"
    end

    def kinds(answers) = (answers.empty? ? ["nil"] : answers).map { |answer| answer_kind(answer) }.uniq

    # `[site, cell, answer]` of one row; a site is `entry \t location \t method`.
    def split_row(row)
      entry, location, method, cell, answer = row.split("\t", 5)
      ["#{entry}\t#{location}\t#{method}", cell, answer]
    end

    # Site => the set of answers logged there.
    def answer_sets(rows)
      rows.each_with_object(Hash.new { |hash, key| hash[key] = Set.new }) do |row, sets|
        site, _, answer = split_row(row)
        sets[site] << answer
      end
    end

    # Site => the set of cells its rows were logged in.
    def site_cells(rows)
      rows.each_with_object(Hash.new { |hash, key| hash[key] = Set.new }) do |row, cells|
        site, cell, = split_row(row)
        cells[site] << cell
      end
    end

    # Every changed site of one corpus, sorted by class, cell and site. A changed site is reported in each cell the
    # base run logged it in (the head run's, for a site new at head): an answer that turns gradual because its
    # argument did is one LOSS in the base cell, not a LOSS and a SHIFT in two.
    def classify(corpus, base_rows, head_rows, adjudications = [])
      before = answer_sets(base_rows)
      after = answer_sets(head_rows)
      base_cells = site_cells(base_rows)
      head_cells = site_cells(head_rows)
      changes = (before.keys | after.keys).flat_map do |site|
        old = before.fetch(site, Set.new)
        new = after.fetch(site, Set.new)
        next [] if old == new

        cells = base_cells.key?(site) ? base_cells[site] : head_cells[site]
        cells.sort.map { |cell| change(corpus, site, cell, old, new, adjudications) }
      end
      changes.sort_by { |c| [SITE_CLASSES.index(c.klass), CELLS.index(c.group) || CELLS.size, c.cell, c.site] }
    end

    def change(corpus, key, cell, old, new, adjudications)
      entry, location, method = key.split("\t")
      site = "#{entry} #{location} #{method}"
      removed = (old - new).to_a.sort
      added = (new - old).to_a.sort
      head = new.to_a.sort
      adjudication = adjudications.find do |a|
        a["corpus"] == corpus && a["site"] == site && a["cell"] == cell && Array(a["head"]).sort == head
      end
      klass = if adjudication&.fetch("verdict") == "fix"
                "FIX"
              else
                change_class(entry, old.to_a, new.to_a, removed, added)
              end
      Change.new(klass: klass, entry: entry, site: site, cell: cell, removed: removed, added: added, head: head,
                 adjudication: adjudication)
    end

    # Receiver/argument cell => the distinct `try_dispatch` sites of a multi-overload method in `rows` (the base run),
    # a site counted once in each cell it was logged in.
    def multi_overload_sites(rows)
      site_cells(rows).each_with_object(Hash.new(0)) do |(site, cells), counts|
        next unless site.start_with?("#{RATE_ENTRY}\t")

        cells.each do |cell|
          next unless cell.end_with?("/multi") && RECEIVERS.include?(cell.split("/").first)

          counts[cell.delete_suffix("/multi")] += 1
        end
      end
    end

    # One corpus's `[changes, report lines, problems]` from its two child runs (`"classified"` rows each); the rate's
    # denominator is the base run's. A problem is a precise cell whose rate is above {RATE_LIMIT}, or a row with no
    # site that resolves to a core multi-overload method ({.unanchored_problems}).
    def corpus(name, base_run, head_run, adjudications)
      base_rows = base_run.fetch("classified")
      head_rows = head_run.fetch("classified")
      changes = classify(name, base_rows, head_rows, adjudications)
      problems = rate_problems(name, changes, base_rows) + unanchored_problems(name, base_rows, head_rows)
      [changes, report(name, changes, base_rows), problems]
    end

    # An unanchored core multi-overload answer is the kind of call ADR-140 changes; with no site it would be classed
    # under a path-wide key, where one LOSS hides among every other unanchored row of the file. The run fails instead,
    # until the call that dispatches it pushes its node ({Log.outer}).
    def unanchored_problems(name, *runs)
      runs.flat_map do |rows|
        rows.filter_map do |row|
          site, cell, = split_row(row)
          site.tr("\t", " ") if UNANCHORED_CORE_MULTI.match?(cell)
        end
      end.tally.map do |site, count|
        "#{name}: #{count} unanchored row(s) resolve to a core multi-overload method: #{site}"
      end
    end

    def rate_problems(name, changes, base_rows)
      denominators = multi_overload_sites(base_rows)
      RECEIVERS.filter_map do |receiver|
        cell = "#{receiver}/precise"
        losses, sites = rate(changes.select { |c| c.group == cell }, denominators.fetch(cell, 0))
        "#{name}: cell #{cell} #{rate_text(losses, sites, true)}" if above?(losses, sites)
      end
    end

    def rate(changes, sites)
      [changes.count { |c| c.entry == RATE_ENTRY && c.klass == "LOSS" && c.multi? && !c.adjudicated? }, sites]
    end

    def above?(losses, sites) = sites.positive? && 100.0 * losses / sites > RATE_LIMIT

    # The report of one corpus: totals, one line per cell, then one line per changed site.
    def report(corpus, changes, base_rows)
      denominators = multi_overload_sites(base_rows)
      unanchored = base_rows.count { |row| split_row(row)[1].start_with?("unanchored") }
      lines = ["#{corpus}: #{changes.size} changed sites (#{counts(changes)}); base rows #{base_rows.size}, " \
               "unanchored #{unanchored}"]
      CELLS.each { |cell| lines << cell_line(cell, changes.select { |c| c.group == cell }, denominators) }
      changes.each do |c|
        note = c.adjudication ? "\t# #{c.adjudication['verdict']}: #{c.adjudication['reason']}" : ""
        lines << "  #{c.klass}\t#{c.cell}\t#{c.site}\t#{c.removed.join(' ; ')}\t->\t#{c.added.join(' ; ')}#{note}"
      end
      lines
    end

    def cell_line(cell, changes, denominators)
      returns, others = changes.partition { |c| c.entry == RATE_ENTRY }
      line = "  cell #{cell}: returns #{counts(returns)}; other entries #{counts(others)}"
      return line unless RECEIVERS.any? { |receiver| cell.start_with?("#{receiver}/") }

      unreviewed = changes.count { |c| %w[SHIFT GAIN].include?(c.klass) && !c.adjudicated? }
      line += "; unadjudicated SHIFT+GAIN #{unreviewed}" if cell.start_with?("core/")
      losses, sites = rate(changes, denominators.fetch(cell, 0))
      "#{line}; #{rate_text(losses, sites, cell.end_with?('/precise'))}"
    end

    def rate_text(losses, sites, gated)
      return "LOSS rate #{losses}/0 (no multi-overload try_dispatch site at base)" if sites.zero?

      mark = gated && above?(losses, sites) ? " ABOVE #{RATE_LIMIT}%" : ""
      format("LOSS rate %<l>d/%<s>d = %<r>.2f%%%<m>s", l: losses, s: sites, r: 100.0 * losses / sites, m: mark)
    end

    def counts(changes) = SITE_CLASSES.map { |klass| "#{klass} #{changes.count { |c| c.klass == klass }}" }.join(", ")

    # The adjudication list of `--adjudications FILE`, validated.
    def load_adjudications(path)
      return [] if path.nil?

      entries = YAML.safe_load_file(path).fetch("adjudications")
      entries.each do |entry|
        missing = %w[corpus site cell head verdict reason].reject { |field| entry.key?(field) }
        raise ArgumentError, "adjudication #{entry.inspect} lacks #{missing.join(', ')}" unless missing.empty?
        unless VERDICTS.include?(entry["verdict"])
          raise ArgumentError,
                "adjudication verdict #{entry['verdict'].inspect}"
        end
      end
      entries
    end

    # One problem line per adjudication no change matched.
    def stale_adjudications(adjudications, changes)
      used = changes.filter_map(&:adjudication)
      (adjudications - used).map do |a|
        "stale adjudication: #{a['corpus']} #{a['site']} (#{a['cell']}) did not change to #{Array(a['head']).inspect}"
      end
    end
  end
end
