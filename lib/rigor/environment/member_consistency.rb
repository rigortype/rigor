# frozen_string_literal: true

module Rigor
  class Environment
    # ADR-112 WD5 / issue #1075 — the consistency rule for one member declared by two sources. It replaces
    # ADR-32 WD13's "`sig/` wins per member": a `sig/` declaration and an inline (`@rbs` / `#:`) one of the
    # same member are compared instead of ranked.
    #
    # - **Consistent** — in every type position one side's type is a subtype of the other's, decided from
    #   the two declarations alone ({Comparator#subset?}). `untyped` (and
    #   `void` / `top`, which RBS defines as the same top type) is consistent with everything and is the
    #   least precise answer, so a migrating project's `sig/ -> untyped` beside an inline `-> void` stays
    #   quiet (ADR-93's herb case). The two merge to the more precise side: when every position of the
    #   inline member is at least as precise as `sig/`'s and one is strictly more, the inline member binds
    #   and the `sig/` one stands down; otherwise `sig/` binds. Nothing is reported either way. The merge
    #   takes the narrower type in parameter positions too, which is the author's stated contract.
    # - **Contradiction** — proven: some position every call fills whose two types are disjoint by the RBS
    #   class hierarchy ({RbsProof}), positional arity ranges that cannot meet, or a keyword one side
    #   requires and the other cannot take in any form.
    #   `sig/` still binds, so the class builds, and the run reports `rbs.contradicting-signature` as an
    #   error.
    # - **Undecided** — everything else: a position Rigor cannot read faithfully, two types it cannot prove
    #   disjoint, shapes that differ without contradicting, overloads that do not pair one to one, or each
    #   side more precise in a different position. `sig/` binds and the dropped inline member is reported
    #   at `:info` under ADR-32 WD12, as every inline member was before.
    #
    # The false-positive discipline holds the DEFINITION of a contradiction (ADR-112 WD5): every doubt
    # lands in "undecided". {Comparator} carries the type work and says what counts as a proof.
    #
    # The same comparison answers `rbs-extended.md`'s "an annotation whose refinement exceeds the ordinary
    # RBS contract is a conflict": a member-level `rigor:v1:return:` / `rigor:v1:param:` payload disjoint
    # from the member's own declared type is reported under the same identifier.
    #
    # The comparison works on one member PAIR and knows nothing about where either side came from, so a
    # third source (ADR-112's `@extrbs`, #1073) plugs in as another caller of {Comparator#compare}.
    #
    # Pure over RBS AST members: no environment is consulted, so {RbsLoader} derives the same answer from its
    # inputs at build time and on an environment-cache HIT.
    module MemberConsistency # rubocop:disable Metrics/ModuleLength
      # One outcome per `(class, method, kind)` key two sources declare, or per member whose refinement
      # exceeds its own declared type (`outcome: :refinement`). `signature_path` / `signature_line` locate
      # the `.rbs` member (nil for a refinement record read off an inline member); `virtual_name` is the
      # synthesized buffer name of the inline source (nil for a refinement record read off a `.rbs` member).
      Record = Data.define(:class_name, :method_name, :kind, :outcome, :detail, :signature_path,
                           :signature_line, :virtual_name)

      # What the environment build needs from the rule: which inline keys stand down, and which `.rbs`
      # members stand down per file (because the inline side was the more precise one).
      Resolution = Data.define(:records, :inline_standdowns, :signature_standdowns)

      EMPTY = Ractor.make_shareable(
        Resolution.new(records: [], inline_standdowns: Set.new, signature_standdowns: {})
      )

      # Outcomes that report, and how loud.
      ERROR_OUTCOMES = %i[contradiction refinement].freeze
      INFO_OUTCOMES = %i[undecided].freeze

      NO_RECORDS = [].freeze
      # Issue #3827 — the verdict for a member one of whose names a wildcard `use` may import.
      UNCERTAIN_IMPORT = [:undecided, "a type name may be one a wildcard `use` imports"].freeze
      # Issue #3944 — the verdict for one module mixed in with different type arguments from the two
      # sources: one mixin whatever the arguments, but the arguments differ, so they cannot be
      # judged equal and `sig/` binds.
      ARG_MISMATCHED_MIXIN = [:undecided, "the same module is mixed in with different type arguments"].freeze
      private_constant :NO_RECORDS, :UNCERTAIN_IMPORT, :ARG_MISMATCHED_MIXIN

      # The key kinds {.member_keys} gives a variable member.
      VARIABLE_KINDS = %i[instance_variable class_instance_variable].freeze

      # What a disjointness proof may lean on (ADR-112 WD5, #1075): the RBS class hierarchy the analysis
      # itself uses, restricted to classes Ruby core and the stdlib declare. Never Ruby constants loaded in
      # the analyzer process — those depend on which libraries happen to be required, and rbs and Ruby
      # disagree about some of them (`Tempfile < File` in rbs, `< Delegator` in Ruby). Never a class the
      # project declares, whether in `sig/`, inline or only in Ruby: a project `sig/` routinely omits a
      # superclass (`class Admin` for `Admin < User`), and a `Struct.new` / `Data.define` / `Class.new`
      # constant has none in RBS at all, so the rest of Rigor never reads two of them as disjoint either.
      #
      # A core or stdlib class may be reopened by the project (a `sig/` monkeypatch); the proof still
      # counts it, since a reopening can add modules but never change the superclass chain a class-versus-
      # class answer reads. Nothing here depends on which files the run was given, so `rigor check lib` and
      # `rigor check lib/one.rb` report the same rows.
      #
      # Only the reported rows are derived with a proof; the environment build is not, and needs none:
      # a contradiction and an undecided pair both keep the `.rbs` member, so a proof changes a row's
      # severity and never which declaration binds.
      class RbsProof
        # Core and stdlib classes whose RBS ancestry disagrees with Ruby's, excluded from every proof on
        # both sides of each disagreement. rbs 4.2 declares `class Tempfile < File` where the `tempfile`
        # library defines `Tempfile < Delegator` (so RBS reads `Tempfile` and `Delegator` as unrelated),
        # `class Random` with no superclass where Ruby has `Random < Random::Base`, and
        # `class Gem::MissingSpecError` with no superclass where RubyGems has it `< Gem::LoadError`. A pair
        # naming one of these is undecided. `spec/rigor/environment/member_consistency_ancestry_guard_spec.rb` compares
        # every candidate class's RBS chain with Ruby's and fails on a disagreement missing from this list,
        # so an rbs or Ruby bump that introduces one fails CI instead of reporting an error on correct code.
        UNRELIABLE_ANCESTRY = %w[Tempfile Delegator Random Random::Base Gem::MissingSpecError].to_set.freeze

        # The other direction of the same disagreements: for each class above, the named ancestors RBS declares
        # that Ruby's own hierarchy lacks. A subtype check that reads the analyzer process's loaded classes
        # (`Inference::Acceptance`) must not refute `Tempfile <= IO` from Ruby's `Tempfile < Delegator`
        # (#3321), but `Tempfile <= Integer` is refuted by both hierarchies and stays refuted. A class absent
        # here has no such ancestor (rbs 4.2 gives `Random` only an unnamed module). The ancestry guard spec
        # derives this table afresh and fails when it drifts.
        RBS_ONLY_ANCESTORS = {
          "Tempfile" => %w[File IO Enumerable File::Constants Object Kernel PP::ObjectMixin].to_set.freeze
        }.freeze

        # Issue #4239 — core and stdlib names RBS declares as separate classes and Ruby binds to one object, so no
        # proof may call two of them unrelated: `Net::HTTPServerException` is `Net::HTTPClientException`, each
        # `OpenSSL::PKey::*Error` is `OpenSSL::PKey::PKeyError` (openssl 4), and `JSON::State` is
        # `JSON::Ext::Generator::State`. rbs 4.3 declares only the first of the two `Net` names, so that pair is
        # listed ahead of a signature that declares both. Two names under `Errno::` are covered by
        # {ALIASED_NAMESPACE} instead: which of them share an errno, and so a class, depends on the platform
        # (`Errno::EAGAIN` and `Errno::EWOULDBLOCK` nearly everywhere). The ancestry guard spec finds the pairs
        # afresh and fails on one missing here.
        ALIASED_NAMES = %w[
          Net::HTTPServerException Net::HTTPClientException
          OpenSSL::PKey::PKeyError OpenSSL::PKey::DHError OpenSSL::PKey::DSAError OpenSSL::PKey::ECError
          OpenSSL::PKey::RSAError
          JSON::State JSON::Ext::Generator::State
        ].to_set.freeze
        ALIASED_NAMESPACE = "Errno::"

        # @param loader — the project's {RbsLoader}, whose built environment answers the hierarchy.
        def initialize(loader)
          @loader = loader
          @ancestors = {}
        end

        # The RBS ancestor names of `name` (itself first) when its primary RBS declaration is a class from
        # Ruby core or the stdlib, or nil.
        def class_ancestors(name)
          key = name.to_s.delete_prefix("::")
          return @ancestors[key] if @ancestors.key?(key)

          @ancestors[key] = core_class_ancestors(key)
        end

        # True when `left` and `right` are proven to be two classes with no instance in common: {#class_ancestors}
        # answers for both, neither list holds the other, and the two names cannot be one object
        # ({.possibly_one_object?}). False says only that nothing was proven.
        def unrelated_classes?(left, right)
          left_key = left.to_s.delete_prefix("::")
          right_key = right.to_s.delete_prefix("::")
          left_ancestors = class_ancestors(left_key)
          right_ancestors = class_ancestors(right_key)
          return false if left_ancestors.nil? || right_ancestors.nil?
          return false if left_ancestors.include?(right_key) || right_ancestors.include?(left_key)

          !self.class.possibly_one_object?(left_key, right_key)
        end

        # True when Ruby may bind the two names to one class object although RBS declares each on its own.
        def self.possibly_one_object?(left, right)
          return true if left.start_with?(ALIASED_NAMESPACE) && right.start_with?(ALIASED_NAMESPACE)

          ALIASED_NAMES.include?(left) && ALIASED_NAMES.include?(right)
        end

        private

        def core_class_ancestors(key)
          return nil if UNRELIABLE_ANCESTRY.include?(key)
          return nil unless @loader.core_or_stdlib_class?(key) && !@loader.rbs_module?(key)

          ancestors = @loader.ancestor_names_for(key)
          ancestors.first == key ? ancestors : nil
        end
      end

      class << self
        # @param signature_members — `{[class, method, kind] =>
        #   [signature_path, member, visibility, imports, nesting]}`, the first project `.rbs` member
        #   declaring each key, with its effective visibility, its file's {Imports} (nil for a file
        #   without a `use`) and its lexical nesting.
        # @param inline_members — `[[virtual_name, class_name, member, visibility, nesting, imports], ...]`, every
        #   member the inline sources declare, with the lexical nesting {.member_keys} keys a mixin by and its
        #   source's {Imports}.
        # @param shadowable — the first segment of every class / module name the project's inputs declare
        #   ({Comparator#initialize}).
        # @param proof — an {RbsProof} for the reported rows, or nil for the environment build.
        # @return a {Resolution}. Records are sorted and deduplicated; silent outcomes are recorded too, so a
        #   caller can see what merged where.
        def resolve(signature_members, inline_members, shadowable: Set.new, proof: nil)
          return EMPTY if inline_members.empty?

          # Loaded here rather than with the file: {RbsLoader} requires this module on every run, and only a
          # project with inline RBS ever compares anything.
          require_relative "member_consistency/comparator"
          require_relative "member_consistency/imports"

          state = { comparator: Comparator.new(shadowable, proof: proof), records: [], inline: Set.new,
                    signature: Hash.new { |hash, file| hash[file] = Set.new }, checked: {}.compare_by_identity }
          inline_members.each do |virtual_name, class_name, member, visibility, nesting, imports|
            resolved = Imports.member(imports, member)
            state[:records].concat(refinement_records(state, class_name, resolved || member, nil, virtual_name))
            resolve_member(state, signature_members,
                           [virtual_name, class_name, member, visibility, nesting, imports, resolved])
          end
          Resolution.new(
            records: state[:records].uniq.sort_by { |r| record_sort_key(r) }.freeze,
            inline_standdowns: state[:inline].freeze,
            signature_standdowns: state[:signature].transform_values(&:freeze).freeze
          )
        end

        # The `[method_name, kind]` pairs one RBS member contributes to a definition build, mirroring
        # `RBS::DefinitionBuilder::MethodBuilder#build_instance` / `#build_singleton` — which is what decides
        # whether two members collide. An attribute contributes its reader and / or writer name (`foo`,
        # `foo=`), an alias its new name, and `def self?.x` both sides. An `overloading?` member (`def x: ...
        # | ...`) contributes NOTHING: rbs files those under `overloads` rather than `originals`, so they are
        # designed to compose with an existing declaration and are never compared against it.
        def member_method_keys(member)
          case member
          when ::RBS::AST::Members::MethodDefinition then method_definition_keys(member)
          when ::RBS::AST::Members::AttrReader then [[member.name, member.kind]]
          when ::RBS::AST::Members::AttrWriter then [[:"#{member.name}=", member.kind]]
          when ::RBS::AST::Members::AttrAccessor then [[member.name, member.kind], [:"#{member.name}=", member.kind]]
          when ::RBS::AST::Members::Alias then [[member.new_name, member.kind]]
          else []
          end
        end

        # Issue #2440 — every key one RBS member contributes to a definition build: its method keys
        # ({.member_method_keys}) and, for an instance variable (`@x: T`) or a class instance variable
        # (`self.@x: T`), `[:@x, :instance_variable]` / `[:@x, :class_instance_variable]`. rbs 4.2 raises
        # `InstanceVariableDuplicationError` / `ClassInstanceVariableDuplicationError` for two of those in one
        # class even when the types agree, so a `sig/` and an inline declaration of one has to be reconciled
        # like a method. A method name never starts with `@`, so the two key spaces cannot meet. A class
        # variable (`@@x`) contributes nothing: rbs does not reject a duplicate. Neither does an attribute's
        # implied instance variable, which rbs lets an explicit `@x` declaration override.
        #
        # A mixin (`include M`, `extend M`, `prepend M`) is keyed by the lexical nesting of the declaration
        # it sits in and the module and type arguments as its file's `use` imports read them
        # (`[:"A/C|::Ledger::M[String]", :include]` after `use Ledger::M`, issue #3863): rbs 4.2 counts
        # every instance variable `M` declares once per declaration of the class that mixes it in, so the
        # same module mixed in from `sig/` and inline raises `InstanceVariableDuplicationError ... in ::M`
        # for the class (rbs 4.4.0 counts one declaration once, so there only the duplicate mixin remains). Two
        # spellings of one module pair, and one spelling of two modules does not stand
        # down. A name no import resolves still resolves through the nesting it is written in, so
        # `include M` inside `module A; class C` (`A::M` when that exists) and inside `class A::C` (`::M`)
        # are different mixins. `rbs-inline --output` mirrors the Ruby file's nesting and copies its `use`
        # lines, so its committed output still pairs with the inline buffer. A mixin with different
        # arguments keys differently and is left alone. When a wildcard `use` leaves the name uncertain on
        # one side only, a candidate on the certain side whose module the uncertain spelling may read as
        # pairs as undecided ({#asymmetric_mixin_pairs}). Two members sharing a mixin key declare
        # no method types to compare,
        # so they read as equal.
        #
        # `nesting` is the declaration names as written, outermost first, joined by `/`
        # ({RbsLoader.each_declared_member}); nil keys a mixin by its spelling alone.
        #
        # Kept apart from {.member_method_keys} on purpose: the plugin-signature plans key collisions by
        # method only, and this rule is the inline-vs-`sig/` one.
        def member_keys(member, nesting = nil)
          case member
          when ::RBS::AST::Members::InstanceVariable then [[member.name, :instance_variable]]
          when ::RBS::AST::Members::ClassInstanceVariable then [[member.name, :class_instance_variable]]
          when ::RBS::AST::Members::Include then [[mixin_key(member, nesting), :include]]
          when ::RBS::AST::Members::Extend then [[mixin_key(member, nesting), :extend]]
          when ::RBS::AST::Members::Prepend then [[mixin_key(member, nesting), :prepend]]
          else member_method_keys(member)
          end
        end

        # The mixin kind of `member` (`:include`, `:extend`, or `:prepend`), or nil for a non-mixin.
        def mixin_kind(member)
          return :include if member.is_a?(::RBS::AST::Members::Include)
          return :extend if member.is_a?(::RBS::AST::Members::Extend)

          :prepend if member.is_a?(::RBS::AST::Members::Prepend)
        end

        # The module name a mixin key carries (`:"Book|::Ledger::Entry[String]"` reads `::Ledger::Entry`).
        def mixin_module_name(method_name)
          method_name.to_s.split("|", 2).last.to_s.sub(/\[.*\z/m, "")
        end

        # `[decls, imports]` for one RBS source ({Imports.of} the `use` directives heading it), or nil when it
        # does not parse.
        def parse_source(name, content)
          require_relative "member_consistency/imports"

          _buffer, directives, decls = ::RBS::Parser.parse_signature(
            ::RBS::Buffer.new(name: name.to_s, content: content)
          )
          [decls, Imports.of(directives)]
        rescue ::RBS::BaseError
          nil
        end

        # Whether a key `kind` names a variable rather than a method.
        def variable_kind?(kind)
          VARIABLE_KINDS.include?(kind)
        end

        private

        def mixin_key(member, nesting)
          args = member.args.empty? ? "" : "[#{member.args.join(', ')}]"
          # An absolute name resolves the same under either spelling of a nesting, so normalize there:
          # `module A; class C` and `class A::C` spell one nesting two ways (`A/C` vs `A::C`), and the
          # same `include ::M` in both is one member. A relative name resolves THROUGH the nesting as
          # written (`include M` under `module A; class C` may be `A::M`, under `class A::C` commonly
          # `::M`), so its key keeps the nesting exactly as written.
          normalized = if member.name.absolute?
                         nesting.to_s.split("/").flat_map { |part| part.sub(/\A::/, "").split("::") }.join("/")
                       else
                         nesting.to_s
                       end
          :"#{normalized}|#{member.name}#{args}"
        end

        # `inline` carries, last, its source's {Imports} and the inline member as they read it ({Imports.member}): nil
        # when a wildcard leaves a name uncertain, and every key it shares is then undecided (`sig/` binds).
        def resolve_member(state, signature_members, inline)
          _virtual_name, class_name, member, _visibility, nesting, = inline
          # Issue #3863 — keyed as the source's imports read the member, as the signature side is: two
          # spellings of one module pair, and one spelling of two modules does not stand down.
          keyed_member = inline[6] || member
          overlapping = overlapping_pairs(state, signature_members, inline, member, keyed_member, nesting,
                                          class_name)
          return if overlapping.empty?

          verdicts = overlapping.map do |key, path, sig_member, sig_visibility, sig_imports, _nesting, fallback|
            sig_resolved = Imports.member(sig_imports, sig_member)
            record_signature_refinements(state, class_name, sig_member, sig_resolved, path)
            pair = compared_pair(sig_member, sig_imports, sig_resolved, inline)
            # A both-uncertain fallback pair is undecided by construction (the inline side reads
            # nil under its wildcard): forcing UNCERTAIN_IMPORT keeps compared_pair's same-clauses
            # as-written arm from verdicting it :equal against a genuinely different module.
            verdict = fallback ? UNCERTAIN_IMPORT : compare_resolved(state[:comparator], *pair, key[1])
            [key, path, sig_member, verdict, sig_visibility, *pair]
          end
          binds = inline_binds?(state[:comparator], verdicts, overlapping.map(&:first), inline)
          apply_verdicts(state, verdicts, binds, inline[0])
        end

        # Every `sig/` pair {.resolve_member} compares for one inline member: the exact-key pairs,
        # then the three mixin pairings that recover a pair the keys missed (asymmetric wildcard
        # #3863, both-uncertain standdown #3947, argument-mismatched #3944), each blind to the
        # pairs the earlier ones took.
        def overlapping_pairs(state, signature_members, inline, member, keyed_member, nesting, class_name)
          pairs = member_keys(keyed_member, nesting).filter_map do |method_name, kind|
            key = [class_name, method_name, kind]
            owner = signature_members[key]
            owner && [key, *owner]
          end
          pairs += asymmetric_mixin_pairs(signature_members, inline, member, keyed_member, nesting,
                                          class_name, pairs)
          pairs += both_uncertain_standdown_pairs(state, signature_members, member, inline, class_name, pairs)
          pairs + arg_mismatched_mixin_pairs(signature_members, member, keyed_member, nesting, class_name, pairs)
        end

        # Issue #3863 — the asymmetric wildcard case: a mixin whose name one side's wildcard `use` leaves
        # uncertain keys as written, so it shares no key with the other side's resolved absolute name. When
        # a candidate on the certain side is a module the uncertain spelling may read as
        # ({Imports#possible_names}), pair them under the certain side's key: the comparison is undecided
        # (the uncertain side reads nil), `sig/` binds, and the inline mixin stands down under that key.
        # Several readable candidates pair under the first (by key) for the same reason: the drop must be
        # reported, never left for the strip to remove silently under another member's key. Any other
        # shape (both certain under different names, both uncertain — already paired as written above — or
        # no certain name the spelling can read as) does not pair here.
        def asymmetric_mixin_pairs(signature_members, inline, member, keyed_member, nesting, class_name,
                                   overlapping)
          return [] unless mixin_kind(member)

          candidates = signature_members.select do |key, entry|
            mixin_pair_candidate?(key, entry, member, inline, class_name, overlapping)
          end
          return [] if candidates.empty?

          key, entry = candidates.min_by { |candidate_key, _entry| candidate_key[1].to_s }
          uncertain = Imports.member(entry[3], entry[1]).nil?
          canonical = uncertain ? [class_name, *member_keys(keyed_member, nesting).first] : key
          [[canonical, *entry]]
        end

        # Issue #3947 — the both-uncertain remainder: an inline mixin no `sig/` key matches (both
        # sides uncertain pair nowhere asymmetrically) whose name may read as a module an earlier
        # member's standdown already names. The strip removes it under that key either way
        # ({RbsLoader#mixin_reading_standdown?}), so pair it under its own written key and report
        # the drop instead of leaving it silent. Only a standdown recorded earlier in the same
        # inline order counts, which is the shape the fallback can reach.
        def both_uncertain_standdown_pairs(state, signature_members, member, inline, class_name, overlapping)
          return [] unless inline[6].nil? && inline[5]

          readings = inline[5].possible_names(member.name.to_s, inline[4])
          paired = paired_standdown_key(state, member, class_name, readings)
          return [] if paired.nil?

          entry = standdown_entry(signature_members, paired, member, class_name, overlapping, readings)
          return [] if entry.nil?

          [[[class_name, *member_keys(member, inline[4]).first], *entry, :standdown_fallback]]
        end

        # The recorded standdown key (from an earlier inline member) of the same class and kind
        # whose module `member`'s name may read as under its source's imports, or nil.
        def paired_standdown_key(state, member, class_name, readings)
          state[:inline].find do |key_class, key_method_name, key_kind|
            key_class == class_name && key_kind == mixin_kind(member) &&
              readings.include?(mixin_module_name(key_method_name))
          end
        end

        # The `sig/` entry the paired standdown was recorded under, or the first unpaired `sig/`
        # mixin entry of the same class and kind whose module is one `member` may read as (the
        # verdict is forced undecided: the inline side reads nil under its wildcard,
        # even where the compared sides are both non-nil as-written spellings). The readings
        # gate keeps the fallback from pairing an unrelated mixin of the same class when the
        # member already paired its real twin (round 2).
        def standdown_entry(signature_members, paired, member, class_name, overlapping, readings)
          entry = signature_members[paired]
          return entry if entry && !entry_paired?(overlapping, paired, entry)

          bare_readings = readings.map { |reading| reading.delete_prefix("::") }
          signature_members.find do |key, candidate|
            resolved_candidate = Imports.member(candidate[3], candidate[1]) || candidate[1]
            key[0] == class_name && key[2] == mixin_kind(member) &&
              !entry_paired?(overlapping, key, candidate) &&
              bare_readings.include?(mixin_module_name(resolved_candidate.name).delete_prefix("::"))
          end&.last
        end

        # Whether `entry` (under `key`) is already one of this inline member's pairs: by
        # recorded key, or by member identity — an asymmetric pair records under the
        # canonical inline key, so a key-only test lets a later pairing take the same
        # `sig/` entry twice and report the member twice.
        def entry_paired?(overlapping, key, entry)
          overlapping.any? { |pair| pair.first == key || pair[2].equal?(entry[1]) }
        end

        # Whether one `sig/` member is the certain side of an asymmetric mixin pair for `member`: same
        # class and kind, not already paired, uncertain on exactly one side, and the certain side's
        # resolved module is one the uncertain spelling may read as ({Imports#possible_names}) — a
        # wildcard `Ledger::*` can make `Entry` be `::Ledger::Entry` but never `::Other::Entry`, and
        # an aliased certain name pairs by its resolved name, not its alias.
        def mixin_pair_candidate?(key, entry, member, inline, class_name, overlapping)
          return false unless key[0] == class_name && key[2] == mixin_kind(member)
          return false if entry_paired?(overlapping, key, entry)

          names = asymmetric_mixin_names(entry, member, inline)
          !names.nil? && names[:imports].possible_names(names[:uncertain], names[:nesting]).include?(names[:certain])
        end

        # `[certain:, uncertain:, imports:, nesting:]` for an asymmetric mixin pair, or nil when both
        # sides are certain or both uncertain: the certain side's resolved module name, and the
        # uncertain side's spelling with the imports and nesting that bound its readings.
        def asymmetric_mixin_names(entry, member, inline)
          sig_resolved = Imports.member(entry[3], entry[1])
          return nil if sig_resolved.nil? == inline[6].nil?

          if inline[6].nil?
            { certain: sig_resolved.name.to_s, uncertain: member.name.to_s, imports: inline[5], nesting: inline[4] }
          else
            { certain: inline[6].name.to_s, uncertain: entry[1].name.to_s, imports: entry[3], nesting: entry[4] }
          end
        end

        # Issue #3827 — `[sig_side, inline_side]`, the two members as compared: as written when both sources carry
        # the same `use` clauses ({Imports.same?}), else each as its own file's imports read it.
        def compared_pair(sig_member, sig_imports, sig_resolved, inline)
          if Imports.same?(sig_imports, inline[5])
            # Issue #3863 review — same clauses, but a wildcard leaves one side's name uncertain while
            # the other spells it absolutely: the spellings may name different modules, so the pair is
            # undecided (a nil side), not equal as written. Both uncertain or both certain still
            # compare as written, as before.
            return [sig_resolved, inline[6]] if sig_resolved.nil? != inline[6].nil?

            # A mixin pair compares as its imports read it even under one set of clauses: the
            # arguments ride the comparison, and as-written respellings of one module
            # (`Box[Entry]` against `Box[::Ledger::Entry]`) are one mixin, not an
            # argument mismatch.
            if sig_resolved && inline[6] && mixin_kind(sig_member) && mixin_kind(inline[2])
              return [sig_resolved, inline[6]]
            end

            return [sig_member, inline[2]]
          end

          [sig_resolved, inline[6]]
        end

        # Issue #3944 — a `sig/` mixin of the same module as the inline one, under the same class,
        # kind and key spelling but with different type arguments: paired under the `sig/` key.
        # The keyed (imports-read) inline member spells the module as the `sig/` key does, so the
        # comparison is over the arguments alone ({.compare_resolved} judges those undecided).
        def arg_mismatched_mixin_pairs(signature_members, member, keyed_member, nesting, class_name, overlapping)
          return [] unless mixin_kind(member)

          candidates = signature_members.select do |key, entry|
            key[0] == class_name && key[2] == mixin_kind(member) &&
              !entry_paired?(overlapping, key, entry) &&
              mixin_standdown_key?(key[1], keyed_member, nesting)
          end
          return [] if candidates.empty?

          key, entry = candidates.min_by { |candidate_key, _entry| candidate_key[1].to_s }
          [[key, *entry]]
        end

        # Whether `key_method_name` (a recorded mixin key, `Nesting|Name[Args]`) and `member` are
        # one mixin apart from their type arguments: same nesting-and-module key with the `[…]`
        # suffix removed from both. The loader's strip reads the same test ({RbsLoader} #3944).
        def mixin_standdown_key?(key_method_name, member, nesting)
          base = mixin_key(member, nesting).to_s.sub(/\[.*\z/m, "")
          key_method_name.to_s.sub(/\[.*\z/m, "") == base
        end
        public :mixin_standdown_key?

        # The two members compared as {.compared_pair} gives them; a nil side is uncertain.
        def compare_resolved(comparator, sig_member, inline_member, method_name)
          return UNCERTAIN_IMPORT if sig_member.nil? || inline_member.nil?
          return ARG_MISMATCHED_MIXIN if arg_mismatched_mixin?(sig_member, inline_member)

          comparator.compare(sig_member, inline_member, method_name)
        end

        # Whether both sides mix in one module of the same kind with different type arguments.
        def arg_mismatched_mixin?(sig_member, inline_member)
          kind = mixin_kind(sig_member)
          !kind.nil? && kind == mixin_kind(inline_member) &&
            sig_member.args.map(&:to_s) != inline_member.args.map(&:to_s)
        end

        # Records each key's outcome and files the losing side: every `.rbs` member the inline one displaces
        # when it binds, or every shared inline key when `sig/` does.
        def apply_verdicts(state, verdicts, inline_binds, virtual_name)
          verdicts.each do |key, path, sig_member, verdict, _|
            if inline_binds
              state[:signature][path].merge(full_keys(key[0], sig_member))
              verdict = [:inline, nil]
            else
              state[:inline] << key
              verdict = reported_verdict(verdict)
            end
            state[:records] << record(key, verdict, path, sig_member, virtual_name)
          end
        end

        # The inline member binds only when every key it shares is at least as precise inline, one is
        # strictly more, and swapping loses nothing the `.rbs` member said:
        #
        # - each `.rbs` member it displaces declares no key the inline member does not also declare (an
        #   `attr_accessor` in `sig/` against an inline `def foo` would otherwise take `foo=` down with it);
        # - the two have the same effective visibility (a `private def` in `sig/` must not turn public);
        # - every annotation on the `.rbs` member other than a `rigor:v1:return:` / `rigor:v1:param:`
        #   refinement (which the comparison has already weighed) is also on the inline member, so a
        #   predicate, an assertion or an effect envelope written in `sig/` does not vanish (ADR-32 WD12).
        def inline_binds?(comparator, verdicts, shared_keys, inline)
          outcomes = verdicts.map { |verdict| verdict[3].first }
          return false unless outcomes.all? { |outcome| %i[equal inline].include?(outcome) }
          return false unless outcomes.include?(:inline)

          shared = shared_keys.to_set
          verdicts.all? do |_, _, sig_member, _, sig_visibility, sig_side, inline_side|
            full_keys(inline[1], sig_member).all? { |key| shared.include?(key) } &&
              sig_visibility == inline[3] &&
              annotations_kept?(comparator, sig_side, inline_side)
          end
        end

        def annotations_kept?(comparator, sig_member, inline_member)
          kept = comparator.member_annotation_strings(inline_member)
          comparator.member_annotation_strings(sig_member).all? do |string|
            comparator.refinement_directive?(string) || kept.include?(string)
          end
        end

        # A key where the inline side was more precise, but the member as a whole could not bind, lost
        # something the author wrote: that is WD12's "parsed and not honoured", so it reports as undecided.
        def reported_verdict(verdict)
          if verdict.first == :inline
            return [:undecided,
                    "the inline declaration is more precise here but could not replace the `.rbs` member " \
                    "without dropping what it declares"]
          end

          verdict
        end

        def full_keys(class_name, member)
          member_keys(member).map { |method_name, kind| [class_name, method_name, kind] }
        end

        # The `.rbs` line is read only for an outcome that reports it: asking an `RBS::Buffer` for a line
        # builds that buffer's whole line table, a cost a silent merge has no use for.
        def record(key, verdict, path, sig_member, virtual_name)
          line = ERROR_OUTCOMES.include?(verdict[0]) ? member_line(sig_member) : nil
          Record.new(
            class_name: key[0], method_name: key[1], kind: key[2], outcome: verdict[0], detail: verdict[1],
            signature_path: path, signature_line: line, virtual_name: virtual_name
          )
        end

        # `resolved` is `sig_member` as its file's imports read it, or nil when a wildcard leaves a name uncertain;
        # the member as written then proves nothing a relative name would have to, so it is checked instead.
        def record_signature_refinements(state, class_name, sig_member, resolved, path)
          return if state[:checked].key?(sig_member)

          state[:checked][sig_member] = true
          state[:records].concat(refinement_records(state, class_name, resolved || sig_member, path, nil))
        end

        # `path` is the `.rbs` file for a `sig/` member (whose line is then read) and nil for an inline one.
        def refinement_records(state, class_name, member, path, virtual_name)
          conflicts = state[:comparator].refinement_conflicts(member)
          return NO_RECORDS if conflicts.empty?

          method_name, kind = member_method_keys(member).first || [member_name(member), :instance]
          line = path && member_line(member)
          conflicts.map do |detail|
            Record.new(class_name: class_name, method_name: method_name, kind: kind, outcome: :refinement,
                       detail: detail, signature_path: path, signature_line: line, virtual_name: virtual_name)
          end
        end

        def member_name(member)
          member.respond_to?(:name) ? member.name : member.new_name
        end

        def member_line(member)
          location = member.respond_to?(:location) ? member.location : nil
          location.respond_to?(:start_line) ? location.start_line : nil
        end

        # `Symbol#name` and `nil.to_s` are frozen, so the key allocates nothing but itself.
        def record_sort_key(record)
          [record.class_name, record.method_name.name, record.kind.name, record.outcome.name,
           record.virtual_name.to_s, record.signature_path.to_s, record.detail.to_s]
        end

        def method_definition_keys(member)
          return [] if member.respond_to?(:overloading?) && member.overloading?

          case member.kind
          when :instance then [[member.name, :instance]]
          when :singleton then [[member.name, :singleton]]
          else [[member.name, :instance], [member.name, :singleton]] # `def self?.x` defines both sides
          end
        end
      end
    end
  end
end
