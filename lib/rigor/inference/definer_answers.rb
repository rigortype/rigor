# frozen_string_literal: true

require_relative "definer_candidates"

module Rigor
  module Inference
    # ADR-119 WD2 — the per-chain answer functions of {DefinerResolution.resolve}'s questions, split from the read
    # for its size. Each answers, for a chain and a position, the {DefinerCandidates::Hit} of the first project entry
    # at or after the position that answers the question, or nil. Only {DefinerResolution} calls them.
    module DefinerAnswers
      module_function

      # The `:override` question's answer function, built from the caller's block: that block is NOT a per-chain
      # function but `|owner_name| value`, called on each project entry in order, and its first non-nil `value` is
      # the entry's answer, as `[owner_name, value]` (the owner is part of the answer so that two worlds naming
      # different parents disagree). It is the override lints' parent read: the nearest project ancestor after the
      # class whose block answers.
      #
      # Issue #3156 — a class or module the project declares but whose Ruby body records no method, superclass or
      # include (`module PMod; end`, `class AMid` / `end`) is an external entry on the chain, which only its RBS
      # declaration speaks for. The override block answers from RBS, so such an entry is asked too, under the
      # project name it resolves to (`ResolutionChain::Entry#declared_name`); an undeclared external is not.
      def override(scope)
        lambda do |chain, from|
          first_hit(chain, scope, from, askable_external: true) do |name|
            value = yield(name)
            [name, value] unless value.nil?
          end
        end
      end

      def default(scope, method_name, question)
        case question
        when :definer then definer(scope, method_name)
        when :visibility then visibility(scope, method_name)
        when :site then site(scope, method_name)
        else raise ArgumentError, "question #{question.inspect} needs an answer function"
        end
      end

      # The first project entry with a `def` of the name, as `[def node, owner]`.
      def definer(scope, method_name)
        lambda do |chain, from|
          first_hit(chain, scope, from) do |entry|
            node = if entry.side == :singleton
                     scope.singleton_def_for(entry.name,
                                             method_name)
                   else
                     scope.user_def_for(entry.name,
                                        method_name)
                   end
            [node, entry.name] if node
          end
        end
      end

      # ADR-119, amendment 2026-12-02 (A2) — the first project entry that records the name
      # ({DefinerCandidates.records?}: a `def` or a row of the existence table), answering the entry's name. On the
      # singleton side the read asks past an extender's fold copy, so the module that wrote a `module_function`
      # method is the owner and never the class that extends it.
      def site(scope, method_name)
        lambda do |chain, from|
          first_hit(chain, scope, from) { |entry| entry.name if DefinerCandidates.records?(scope, entry, method_name) }
        end
      end

      # The first project entry that records the name (a discovered method, an instance `def` the def table
      # holds, or a visibility change such as `private :foo` recorded for it), with its visibility (`:public` where
      # none was stated). Issue #1984 — a singleton-side entry reads its class's singleton slot
      # (`private_class_method :new` records `new` there with no `def`), never the instance one.
      def visibility(scope, method_name)
        lambda do |chain, from|
          first_hit(chain, scope, from) do |entry|
            kind = entry.side == :singleton ? :singleton : :instance
            recorded = side_visibility(scope, entry.name, method_name, kind)
            next unless scope.discovered_method?(entry.name, method_name, kind) || recorded ||
                        (kind == :instance && scope.user_def_for(entry.name, method_name))

            recorded || :public
          end
        end
      end

      def side_visibility(scope, owner, method_name, kind)
        if kind == :singleton
          scope.discovered_method_visibility(owner, method_name, singleton: true) ||
            self_extended_copy_visibility(scope, owner, method_name)
        else
          scope.discovered_method_visibility(owner, method_name)
        end
      end

      # Issue #2059 — a module that `extend`s itself reaches its own instance method from the singleton side, and the
      # extends fold copies that receiverless `def` onto the module's singleton entry, where no singleton slot records
      # it: the instance slot's visibility is what Ruby applies (`module ES; extend self; private def x` makes `ES.x`
      # private). A module function's singleton copy is public whatever its instance copy is, so a `module_function`
      # row for the name in any file answers nil, as does a contested instance slot.
      def self_extended_copy_visibility(scope, owner, method_name)
        node = scope.singleton_def_for(owner, method_name)
        return nil if node.nil? || !node.receiver.nil?
        return nil unless scope.discovered_extends[owner.to_s]&.include?(owner.to_s)
        return nil if scope.discovery.contested?(:discovered_method_visibilities, [owner.to_s, method_name.to_sym])
        return nil if module_function_row?(scope, owner, method_name)

        scope.discovered_method_visibility(owner, method_name)
      end

      # Whether any file's deferred ranges carry a `module_function` row (`:both` or `:singleton`) for the name on
      # `owner` (`ModuleFunctionState`).
      #
      # Issue #2161 — the answer reads every file's rows, so it records `visibility:<owner>#<name>` whichever way it
      # answers: `ScopeIndexer.visibility_entries` carries each file's rows of this shape, so a file that starts or
      # stops writing one fires the key. A swap from `private :x` to `module_function :x` in a reopening leaves the
      # file's visibility table and declared classes as they were, and fires nothing else. The caller's own
      # visibility reads record the same key today; this one keeps the reader's edge where it reads.
      #
      # Issue #2209 — a row named {ModuleFunctionState::ANY_ROW_NAME} (a `module_function` spelling whose names the
      # prescan cannot read) stands for every name of its owner, so it counts too, and its key is read as well
      # ({ModuleFunctionState.row_names}).
      def module_function_row?(scope, owner, method_name)
        names = ModuleFunctionState.row_names(method_name).each { Analysis::DependencyRecorder.read_visibility(owner, it) }
        scope.discovered_deferred_ranges.each_value.any? do |rows|
          rows.any? do |(_start, _finish, row_name, kind, row_owner)|
            names.include?(row_name) && row_owner == owner.to_s && kind != :instance
          end
        end
      end

      # The key of a name's slot in the visibility table on `kind`'s side (`ScopeIndexer#visibility_slot`).
      def visibility_slot(method_name, kind)
        kind == :singleton ? [:singleton, method_name.to_sym] : method_name.to_sym
      end

      # The first entry at or after `from` whose block answers. The default answer functions are handed the project
      # entry; the override one (`askable_external:`) is handed a name, and also asks an external entry the project
      # declares.
      def first_hit(chain, scope, from, askable_external: false)
        index = from - 1
        found = nil
        chain.search(scope, from) do |entry|
          index += 1
          next unless (name = entry.external? ? askable_external && entry.declared_name(scope) : entry.name)

          answer = yield(askable_external ? name : entry)
          next if answer.nil?

          found = DefinerCandidates::Hit.new(answer, name, index, entry.side)
        end
        found
      end

      private_class_method :side_visibility, :self_extended_copy_visibility, :module_function_row?, :first_hit
    end
  end
end
