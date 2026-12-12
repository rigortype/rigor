# frozen_string_literal: true

require_relative "../../source/reflective_call"
require_relative "../../type"
require_relative "../dynamic_origin"
require_relative "../external_ancestor_resolution"
require_relative "../method_dispatcher"

module Rigor
  module Inference
    module CallLadder
      # The `top_level_def` rung of the call ladder (ADR-116 WD12): an implicit-self call — or an
      # explicit-receiver `send` / `__send__` target (#3970) — of a name the project defines as a
      # top-level `def`, answered by re-typing that `def`'s body, where the call's own `self` (or the
      # send's receiver) does not answer the name itself. `ExpressionTyper` asks it in a call's ladder,
      # behind the literal-`send` rung. {ExpressionTyper} is not required here: it requires this file,
      # and `Scope` is loaded before either.
      #
      # {.try_call} is the rung, asked with the call's site and the walking typer, and the module's one entry: only the
      # ladder's entries ask it, so it has no second entry. Every other function is private to the module.
      #
      # The module holds no state. It reads the scope as `typer.scope` and calls back three methods of the typer:
      # `positional_correspondence` and `infer_user_method_return`, which re-type the body, and
      # `resolve_user_def_through_ancestors`, which the instance-side veto asks. `CallLadder::PORT` lists them. A
      # function that only reads the scope takes it as a parameter and never sees the typer.
      module TopLevelDef
        module_function

        # v0.0.3 A — implicit-self calls prefer a same-named top-level `def` over RBS dispatch. Without this, a
        # helper like `def select(...)` defined inside an `RSpec.describe ... do ... end` block mis-routes
        # through `Enumerable#select` / `Object#select` and the caller observes `Array[Elem]` instead of the
        # helper's actual return type. The implicit-self check fires only for `node.receiver.nil?` (true
        # implicit self), so a plain explicit-receiver call is unaffected; an explicit-receiver
        # `send` / `__send__` target asks the receiver question instead (#3970, {.explicit_send_veto}).
        #
        # Issue #316 — the lookup goes through the confidence-gated `Scope#bindable_top_level_def_for`, not the
        # raw table: inside a block whose `self` is unmodelled, a top-level `def` from ANOTHER file is not
        # evidence about which method the call reaches, so the bind is declined and the call widens.
        #
        # Issue #618 — the binding is a fallback for names the enclosing `self` does NOT answer, not a
        # first-choice tier. A top-level `def` is a private method on `Object`, the last link of every MRO, so
        # whenever the call's own `self` carries the name the class wins at runtime and the top-level body is
        # never reached. Binding regardless of `self_type` inverted that: a top-level `def text` typed the
        # member read inside `class Line < Struct.new(:text); def shout = text.upcase; end` as the def's `nil`
        # and fired `undefined method 'upcase' for nil` on correct code. The candidate is still looked up
        # first — that lookup is a hash probe and owns the ADR-46 cross-file dependency edge — and
        # {.self_type_answers?} then vetoes the bind for a name the enclosing class answers itself.
        #
        # Issue #963 item 2 — {.plugin_member_answers?} is the second veto, for the members no source the
        # engine walks can enumerate: a plugin's `dynamic_return` answer and the ADR-16 synthetic-method
        # index. They are members of `self` exactly as an `attr_reader` is, so a top-level `def` must not
        # bind ahead of them either.
        #
        # Issue #2861 — a bind the #316 gate declines answers `Dynamic[Top]`, never the RBS method of the same name: the
        # block's real `self` reaches either a same-named method of its own or the top-level `def`, which shadows
        # `Kernel#format` and every other `Object` / `Kernel` method on the way. Falling through typed
        # `format(r).bit_length` against `Kernel#format`'s `String` on code that runs the project's `def format`.
        #
        # The rung, asked with the call's site. The method name is the site's, not the call node's, and so are the
        # receiver, the argument types and the block type.
        def try_call(site, typer)
          node = site.call_node
          receiver = site.receiver
          arg_types = site.args
          method_name = site.method_name
          block_type = site.block_type
          # Issue #3970 — an explicit-receiver `send` / `__send__` target reaches the top-level `def`
          # as surely as an implicit-self call does: the def is a private `Object` method ahead of
          # `Kernel` in every MRO and `send` ignores visibility. A plain explicit call (`x.format`)
          # and an explicit `public_send` (which cannot reach a private method) stay declined here.
          explicit_send = !node.receiver.nil? && explicit_send_target?(node, method_name, arg_types.size)
          return nil if !node.receiver.nil? && !explicit_send

          # Issue #3970 (review) — the #316 gate is about the block's unmodelled `self`, which an
          # explicit receiver does not depend on: the send reaches the project's top-level `def`
          # whatever block it sits in, cross-file included, so the explicit entry reads the raw table.
          local_def = if explicit_send
                        typer.scope.top_level_def_for(method_name)
                      else
                        typer.scope.bindable_top_level_def_for(method_name)
                      end
          return declined_top_level_def_answer(method_name, typer.scope) if local_def.nil?

          case binding_veto(site, typer, explicit_send)
          when :decline then return nil
          when :dynamic then return cannot_tell_send_answer(typer.scope, node)
          end

          local_inference = infer_top_level_user_method(local_def, receiver, node, arg_types, block_type, typer)
          return local_inference if local_inference

          # The local def matches by name but the inference was disqualified — the parameter shape is too
          # complex for the first-iteration binder (kwargs / optionals / rest), so the body could not be
          # re-typed. `Dynamic[Top]` is the safest answer: RBS dispatch would be wrong (the method is
          # user-defined and shadows whatever ancestor method the dispatch would find), and `Dynamic[Top]`
          # propagates correctly through downstream call chains without surfacing misleading false-positive
          # diagnostics.
          Type::Combinator.untyped
        end

        # Issue #2861 — the answer for an implicit-self call whose top-level `def` the #316 gate declined: nil (dispatch
        # as before) when the project defines no top-level `def` of the name, else `Dynamic[Top]`. The gate declines
        # only where `self_type` is nil, so no member of `self` ({.self_type_answers?}, {.plugin_member_answers?}) can
        # answer.
        def declined_top_level_def_answer(method_name, scope)
          return nil unless scope.opaque_block_self? && scope.self_type.nil?
          return nil if scope.top_level_def_for(method_name).nil?

          Type::Combinator.untyped
        end

        # v0.0.3 A — re-types a top-level (or DSL-block-nested) `def` discovered by `ScopeIndexer` under the
        # `TOP_LEVEL_DEF_KEY` sentinel. Mirrors the `infer_user_method_return` shape but uses the current
        # `scope.self_type` (or implicit `Object`) as the receiver carrier so the body's own self is
        # consistent with the call site's. Returns nil when the parameter shape disqualifies the def, when the
        # body is empty, or when the inference raises.
        def infer_top_level_user_method(def_node, receiver, call_node, arg_types, block_type, typer)
          arg_types, positionals_unknown = typer.positional_correspondence(call_node, arg_types)
          typer.infer_user_method_return(def_node, receiver, arg_types, yield_type: block_type,
                                                                        positionals_unknown: positionals_unknown)
        rescue StandardError
          nil
        end

        # Issue #618 — whether the call's enclosing `self` already answers `method_name`. Only a `self` whose
        # class is KNOWN participates: at genuine top level, and inside a block whose `self` is unmodelled,
        # `scope.self_type` is nil, the predicate is false, and the historical top-level binding stands — that
        # is #316's / #319's territory and this veto stays out of it.
        #
        # The ADR-48 member carriers answer from their own map first: a `StructInstance` / `DataInstance`
        # `self` carries the member set the body reads through, and an anonymous `Struct.new(...)` value has no
        # class name to look anything else up under.
        def self_type_answers?(method_name, typer)
          case (self_type = typer.scope.self_type)
          when Type::Singleton then singleton_self_answers?(self_type.class_name, method_name, typer.scope)
          when Type::Nominal then instance_self_answers?(self_type.class_name, method_name, typer)
          when Type::StructInstance, Type::DataInstance
            self_type.members.key?(method_name.to_sym) || instance_self_answers?(self_type.class_name, method_name,
                                                                                 typer)
          else false
          end
        end

        # Issue #963 item 2 — the plugin arm of the veto: whether a plugin answers `method_name` on the call's
        # own `self`. Asked of `MethodDispatcher.plugin_member_answers?`, which puts the question to the same
        # two tiers dispatch would consult (the gated `dynamic_return` walk and the ADR-16 synthetic-method
        # index), so the veto carries no plugin knowledge of its own.
        #
        # The confidence gate is #618's, unchanged and re-stated here rather than inherited: only a `self`
        # whose class is KNOWN participates. At genuine top level, and inside a block whose `self` is
        # unmodelled, `scope.self_type` is nil, `receiver` is the synthetic `Object` / `Dynamic[Top]` stand-in
        # that {ExpressionTyper#call_receiver_type_for} substitutes, and asking a plugin about THAT receiver would be
        # asking about a `self` the engine has not modelled — #316's / #319's territory, which this stays out of.
        def plugin_member_answers?(site, receiver, method_name, scope)
          return false if scope.self_type.nil?

          node = site.call_node
          # Issue #3369 (review) — a literal-send target's node names `:send`, not the target, so asking
          # plugins about that node gates `dynamic_return` rules on the wrong name and binds the top-level
          # `def` ahead of a plugin member the plain call honours. For such a site, ask the gate-level
          # question instead (#3597's `plugin_member_possible?`): a rule body run on a node that does not
          # write the call says nothing about the target, and "a plugin may answer" is the conservative
          # veto. Any other site — a plain call, whose node names the method, or a synthetic site whose
          # node merely stands in at another call — is asked with its explicit method name.
          if send_target?(node, method_name, site.args.size)
            MethodDispatcher.plugin_member_possible?(
              site: SendTargetName.new(method_name), scope: scope, receiver_type: receiver
            )
          else
            MethodDispatcher.plugin_member_answers?(
              call_node: node, scope: scope, receiver_type: receiver, method_name: method_name
            )
          end
        end

        # The instance side of {.self_type_answers?}: the discovered methods (`def`, `attr_*`,
        # `define_method`, `alias`, and since #619 the `Struct.new` / `Data.define` member readers) of
        # the class or any project ancestor, a `def` reached through its project ancestors (superclass
        # chain and included modules), and an RBS method declared on an owner that PRECEDES `::Object`
        # in the MRO.
        #
        # Issue #633 — the discovery arm walks ancestors because inheritance does not distinguish how a
        # method got there: a superclass `attr_accessor :stext` and an included module's `attr_reader` bind
        # ahead of a top-level `def stext` exactly as an inherited `def` does, and only the latter had a walk.
        #
        # The RBS arm's cut-off is `::Object`, not the own class. A top-level `def` IS a private `Object`
        # instance method, the last link of every MRO, so any declared owner that comes before `::Object`
        # wins at runtime — `Exception#message` for a `StandardError` subclass, `Array#first`,
        # `Comparable#clamp`. What the cut-off keeps out is the tier v0.0.3 A exists for and #316 / #319
        # refined: a name owned by `Object` or `Kernel` themselves (`inspect`, `format`) is at or after the
        # top-level `def`'s own rung, so the historical binding still stands there.
        def instance_self_answers?(class_name, method_name, typer)
          return false if class_name.nil?
          return true if typer.scope.discovered_method_through_ancestors?(class_name, method_name, :instance)
          return true if typer.resolve_user_def_through_ancestors(class_name, method_name)
          return true if rbs_ancestor_answers?(class_name, method_name, typer.scope)

          # Issue #2968 — a class on the chain defines methods under names no table holds (`attr_accessor(*FLAGS)`, a
          # splatted `Struct.new(*FIELDS)`), so the name may be one of them, ahead of the top-level `def`.
          return true if Scope::DiscoveryIndex.open_names_on_chain?(typer.scope, class_name, :instance)

          # Issue #2994 — a class on the chain mixes in a module no table names (`include(*MODS)`, `include helper`),
          # so the name may be that module's, ahead of the top-level `def`.
          Scope::DiscoveryIndex.unnamed_mixin_on_chain?(typer.scope, class_name)
        end

        # The RBS arm of {.instance_self_answers?}. A project class is usually absent from the RBS
        # environment, so the declaration that decides the question is written about an ancestor the project
        # does not declare (`StandardError`, `Array`, `Comparable`) — each is asked on its own terms, and
        # each of them is itself before `::Object` in the reader's MRO by construction.
        #
        # Issue #527 slice 0 — the walk itself lives in {ExternalAncestorResolution}, which reports WHICH
        # declaration answered because the dispatch side needs to dispatch there. This tier only needs to
        # know that one did, so it reads the presence of an answer. Dependency recording stays ON: this
        # arm genuinely read the ancestor's declaration to decide the binding.
        def rbs_ancestor_answers?(class_name, method_name, scope)
          !ExternalAncestorResolution.resolve(class_name, method_name, :instance, scope: scope).nil?
        end

        # The singleton side: a class-body `self` is `Singleton[Foo]`, where an implicit-self call reaches
        # `Foo`'s own class methods before `Object`'s private top-level `def`.
        #
        # Issue #633 — both discovery arms follow the superclass chain, because a subclass inherits its
        # parent's class methods; `Scope` narrows the singleton walk to superclasses for the same reason
        # (an `include`d module's `def self.x` is not callable on the includer).
        def singleton_self_answers?(class_name, method_name, scope)
          return false if class_name.nil?
          return true if scope.discovered_method_through_ancestors?(class_name, method_name, :singleton)
          return true unless scope.singleton_def_through_ancestors(class_name, method_name).first.nil?

          declared = ExternalAncestorResolution.method_definition(class_name, method_name, :singleton, scope: scope)
          return true if ExternalAncestorResolution.declared_on_class?(declared, class_name)

          # Issue #2994 — a class object on the chain that a module no table names may extend through a hook (the
          # `:include_hook` open mark of a class with `include(*MODS)`), a class that `extend(*EMODS)`s, or an extended
          # module whose own module set is unknown, may answer any name ahead of the top-level `def`.
          Scope::ResolutionChain.for(scope, class_name.to_s, :singleton, :methods).unnamed_mixin?
        end

        # The gate-level site a send target offers {MethodDispatcher.plugin_member_possible?}: only the
        # target name, as `ArgumentType::RequiredCall` offers its name to the same question (#3597). No
        # rule body is run on it.
        SendTargetName = Data.define(:name)
        private_constant :SendTargetName

        # Whether `node` is the outer `send` of a literal-send target named `method_name` with
        # `arg_count` target arguments — the exact shape {CallLadder::LiteralSend} builds its target
        # site from, as the {Source::ReflectiveCall} seam reads it (the literal selector's unescaped
        # name, its arguments starting one slot in) and one more argument node than the target takes.
        # The count is what separates a target from an aligned plain call of a user `send`
        # (`send(:send) { }` takes its one argument in even count), and matches
        # {ExpressionTyper#send_target_misaligned?}'s shape.
        def send_target?(node, method_name, arg_count)
          invocation = Source::ReflectiveCall.invocation(node)
          return false unless invocation && invocation.method_name == method_name &&
                              invocation.argument_offset == 1

          node.arguments.arguments.size == arg_count + 1
        end

        # Issue #3970 — whether `node` is an explicit-receiver `send` / `__send__` whose literal target
        # is `method_name` (see {.send_target?}). `public_send` is excluded: it cannot reach the
        # private top-level `def`, so the rung stays out of it exactly as a plain call stays out.
        def explicit_send_target?(node, method_name, arg_count)
          return false unless %i[send __send__].include?(node.name)

          send_target?(node, method_name, arg_count)
        end

        # The cannot-tell answer for a send target whose ahead-of-the-top-level-def question a veto
        # or an undecidable receiver left open (issues #3369, #3970): `Dynamic[top]`, never the RBS
        # declaration the dispatcher fell through to would have read for the name.
        def cannot_tell_send_answer(scope, node)
          DynamicOrigin.untyped(DynamicOrigin::FRAMEWORK_DSL_BOUNDARY, scope: scope, node: node)
        end

        # Issue #3970 — where the explicit send's receiver stands against the top-level `def` (a
        # private `Object` method, the last link of every MRO): `:answers` when a method ahead of
        # `::Object` provably answers the name (the rung declines and the ordinary tiers answer it),
        # `:never` when provably nothing ahead of `::Object` answers (the rung binds the def), and
        # `:may_answer` where the receiver cannot be decided (the rung declines to `Dynamic`).
        def explicit_receiver_verdict(receiver_type, method_name, typer)
          case receiver_type
          when Type::Union then union_receiver_verdict(receiver_type, method_name, typer)
          when Type::StructInstance, Type::DataInstance
            return :answers if receiver_type.members.key?(method_name.to_sym)

            # Issue #3970 (review) — an anonymous layout carries no class name, but its ancestry is
            # the core `Struct` / `Data` one, which reaches `::Object` and answers no name ahead of
            # it that RBS declares there; judge it under that name instead of declining undecided.
            instance_receiver_verdict(receiver_type.class_name || anonymous_layout_class(receiver_type),
                                      method_name, typer)
          when Type::Nominal then instance_receiver_verdict(receiver_type.class_name, method_name, typer)
          when Type::Singleton then singleton_receiver_verdict(receiver_type.class_name, method_name, typer)
          when Type::Constant then instance_receiver_verdict(receiver_type.value.class.name, method_name, typer)
          when Type::Tuple then instance_receiver_verdict("Array", method_name, typer)
          when Type::HashShape then instance_receiver_verdict("Hash", method_name, typer)
          else :may_answer
          end
        end

        # Issue #3970 — the explicit-send arm of {.try_call} as one decision: `:decline` (the receiver
        # provably answers ahead of `::Object`, so the ordinary tiers answer), `:dynamic` (the receiver
        # cannot be decided, or a plugin may answer the target on it — the cannot-tell answer), or
        # `:bind` (nothing ahead of `::Object` answers, so the shared tail binds the top-level def).
        def explicit_send_veto(receiver, method_name, typer)
          verdict = explicit_receiver_verdict(receiver, method_name, typer)
          return :decline if verdict == :answers
          return :dynamic if verdict == :may_answer

          return :dynamic if MethodDispatcher.plugin_member_possible?(
            site: SendTargetName.new(method_name), scope: typer.scope, receiver_type: receiver
          )

          :bind
        end

        # Issue #3970 — {#try_call}'s veto as one decision, for both entries: `:decline` (fall through
        # to the ordinary tiers), `:dynamic` (the cannot-tell answer), or `:bind` (proceed to the
        # shared tail). The implicit-self entry keeps its two vetoes — the enclosing `self` answering
        # the name, and a plugin answering it — where a send target's plugin veto answers `:dynamic`
        # because the plugin tier downstream gates on the outer `:send` node and cannot honour it
        # (#3369 review round 2, #3963); the explicit-send entry puts the receiver question instead
        # ({#explicit_send_veto}).
        def binding_veto(site, typer, explicit_send)
          return explicit_send_veto(site.receiver, site.method_name, typer) if explicit_send
          return :decline if self_type_answers?(site.method_name, typer)

          if plugin_member_answers?(site, site.receiver, site.method_name, typer.scope)
            return send_target?(site.call_node, site.method_name, site.args.size) ? :dynamic : :decline
          end

          # Issue #3970 (review) — only where the rung would otherwise bind: an implicit-self call
          # inside a `BasicObject` descendant never reaches `Object`'s private top-level def, so
          # the cannot-tell answer stands in for the bind (a self that answers the name itself was
          # already declined above, as the explicit arm orders its proven answers first).
          return :dynamic if implicit_object_unreachable?(typer.scope)

          :bind
        end

        # The union arm of {.explicit_receiver_verdict}: every member must agree — a union whose
        # members disagree, or an empty one, cannot be decided.
        def union_receiver_verdict(receiver_type, method_name, typer)
          return :may_answer if receiver_type.members.empty?

          verdicts = receiver_type.members.map { |member| explicit_receiver_verdict(member, method_name, typer) }
          return :answers if verdicts.all? { |verdict| verdict == :answers }
          return :never if verdicts.all? { |verdict| verdict == :never }

          :may_answer
        end

        # The instance side of {.explicit_receiver_verdict}: {#instance_self_answers?} split into its
        # proven answers (a discovered def, a def through the project ancestors, an RBS declaration on
        # an owner before `::Object`) and its may-answers (an open-named or unnamed-mixin chain, where
        # the name may be defined by a method no table enumerates).
        def instance_receiver_verdict(class_name, method_name, typer)
          return :may_answer if class_name.nil?
          return :answers if typer.scope.discovered_method_through_ancestors?(class_name, method_name, :instance)
          return :answers if typer.resolve_user_def_through_ancestors(class_name, method_name)
          return :answers if rbs_ancestor_answers?(class_name, method_name, typer.scope)
          # Issue #3970 (review) — a `BasicObject` descendant's MRO has no `Object`, so the private
          # top-level def is unreachable there however open the chain looks; undecidable, not `:never`.
          return :may_answer if object_unreachable?(class_name, typer.scope)
          return :may_answer if Scope::DiscoveryIndex.open_names_on_chain?(typer.scope, class_name, :instance)
          return :may_answer if Scope::DiscoveryIndex.unnamed_mixin_on_chain?(typer.scope, class_name)

          :never
        end

        # Issue #3970 (review) — whether `class_name`'s instance MRO never reaches `::Object`, so a
        # top-level `def` (a private `Object` method) cannot be reached through it. The RBS ancestry
        # decides when it names the chain; a class RBS does not know falls to the project superclass
        # table. A singleton receiver is NOT judged here: a class object's own ancestry passes
        # `Class`/`Module` to `Object` whatever the class inherits.
        def object_unreachable?(class_name, scope)
          ancestors = ExternalAncestorResolution.instance_ancestor_names(class_name, scope: scope)
          return true if ancestors.include?("BasicObject") && !ancestors.include?("Object")
          return false unless ancestors.empty?

          seen = {}
          current = class_name.to_s
          while (token = scope.discovered_superclasses[current]) && !seen[current]
            seen[current] = true
            resolved = resolve_project_superclass(current, token, scope)
            return true if resolved == "BasicObject"
            return false if resolved == "Object"
            break if resolved.nil?

            current = resolved
          end
          false
        end

        # The qualified class a superclass token written at `class_name` resolves to: the first
        # lexical candidate ({Scope#ancestor_name_candidates}) the project declares, else the bare
        # token — so a nested `B` finds `M::B` and a shadowed `BasicObject` stays the project's
        # own class, never `::BasicObject` (issue #3970 review).
        def resolve_project_superclass(class_name, token, scope)
          candidates = scope.ancestor_name_candidates(class_name, token)
          candidates.find { |candidate| scope.discovered_classes.include?(candidate) } || candidates.last
        rescue StandardError
          token.to_s.delete_prefix("::")
        end

        # The implicit-self arm of {.object_unreachable?}: only an instance `self` can be cut off
        # from `Object` (a singleton `self` reaches it through `Class`).
        def implicit_object_unreachable?(scope)
          self_type = scope.self_type
          return false unless self_type.is_a?(Type::Nominal)

          object_unreachable?(self_type.class_name, scope)
        end

        # The singleton side of {.explicit_receiver_verdict}: {#singleton_self_answers?} split the
        # same way — its proven arms answer, its unnamed-mixin arm only may.
        def singleton_receiver_verdict(class_name, method_name, typer)
          return :may_answer if class_name.nil?

          scope = typer.scope
          return :answers if scope.discovered_method_through_ancestors?(class_name, method_name, :singleton)
          return :answers unless scope.singleton_def_through_ancestors(class_name, method_name).first.nil?

          declared = ExternalAncestorResolution.method_definition(class_name, method_name, :singleton, scope: scope)
          return :answers if ExternalAncestorResolution.declared_on_class?(declared, class_name)
          return :may_answer if Scope::ResolutionChain.for(scope, class_name.to_s, :singleton, :methods).unnamed_mixin?

          :never
        end

        # Issue #3970 (review) — the core layout an anonymous `StructInstance` / `DataInstance`
        # descends from, for {.explicit_receiver_verdict}.
        def anonymous_layout_class(receiver_type)
          receiver_type.is_a?(Type::StructInstance) ? "Struct" : "Data"
        end

        private_class_method :declined_top_level_def_answer, :infer_top_level_user_method, :self_type_answers?,
                             :plugin_member_answers?, :instance_self_answers?, :rbs_ancestor_answers?,
                             :singleton_self_answers?, :send_target?, :explicit_send_target?,
                             :cannot_tell_send_answer, :explicit_receiver_verdict, :instance_receiver_verdict,
                             :singleton_receiver_verdict, :explicit_send_veto, :union_receiver_verdict, :binding_veto,
                             :object_unreachable?, :implicit_object_unreachable?, :anonymous_layout_class,
                             :resolve_project_superclass
      end
    end
  end
end
