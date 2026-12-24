# frozen_string_literal: true

require_relative "../type"
require_relative "../source/node_walker"
require_relative "captured_locals"
require_relative "untyped_arm"

module Rigor
  module Inference
    # Issue #1840 — a branch merge that re-joins the narrowed edges of an untyped local gives it back its
    # untyped binding.
    #
    # Flow narrowing concretizes a `Dynamic[top]` receiver (ADR-83): `x.nil?` splits it into `nil` and
    # `Dynamic[top]`, and `when String` into `String` and `Dynamic[top]`. `Scope#join` unions the edges, so
    # after both merges the local reads `Dynamic[top] | String | nil`. That union is not wrong as a set, but
    # every member is a narrowing of the one untyped value, so it says nothing the pre-branch binding did
    # not. It does, however, hold `nil` beside a nameable class, and `call.possible-nil-receiver` reports
    # `x + "a"` on correct code although neither narrowing alone did.
    #
    # The rule: at a merge, a local whose pre-branch binding is exactly `Dynamic[top]`, that no merged arm
    # writes, and whose joined binding is a union still carrying a `Dynamic` member, is bound to
    # `Dynamic[top]` again.
    #
    # - The write test keeps a nil the program puts there: `x = nil if c` writes `x`, so the join stays
    #   `Dynamic[top] | nil` and still reports. It is syntactic, over every local-write form under the arms
    #   (a pattern capture and a block's write to the outer local included), so a doubtful arm keeps today's
    #   join. It does not see a written nil that a `nil?` edge stripped before the merge (`x = nil if c; if
    #   x.nil? … elsif x.is_a?(String) … end`): that merge's entry is exactly `Dynamic[top]`, and the outer
    #   join's `Dynamic[top] | nil` is one the possible-nil gate declines anyway (#1876).
    # - The `Dynamic`-member test keeps a narrowing whose surviving arms no longer cover the untyped value:
    #   `case x when String then … when Integer then … else raise end` leaves `Integer | String`, which is
    #   what `x` is past it.
    # - Only the `Dynamic[top]` facet: a faceted `Dynamic[T]` carries static knowledge of its own (a
    #   plugin's or a signature's `T`), so a `nil` its narrowing leaves may be one the facet promised. Those
    #   keep today's join.
    #
    # Restoring `Dynamic[top]` is always sound, since every narrowed edge is a subset of it; what it drops
    # is only the nameable arms, which an untyped union never needed to dispatch.
    #
    # Issue #4218 — a local that lists values beside an untyped arm (`:a | Dynamic[top]`, {UntypedArm}) takes the same
    # `nil` from `puts "none" if x.nil?`, a `1` from `puts "one" if x == 1`, and a `String` from `x.is_a?(String)`. A
    # value or a class its pre-branch binding does not have goes. The rest of the join stays, since a value an exited
    # arm narrowed away (`return if x == :a`) is no longer one the local holds. The two edges of a compound test merge
    # the same way ({.edges}).
    module UntypedRejoin
      # The classes a member that is no plain value (a tuple, `non-empty-string`, `Array[String]`) may be mutated to.
      MUTABLE_CLASSES = %w[Array Hash Set String].freeze
      private_constant :MUTABLE_CLASSES

      module_function

      # `joined` with each qualifying local rebound to its `entry` binding. `arms` are the nodes whose
      # evaluation produced the merged scopes (`nil` entries are skipped).
      def apply(joined, entry, arms)
        candidates = nil
        joined.locals.each do |name, type|
          next unless candidate?(entry.locals[name], type) || listed_candidate?(entry.locals[name], type)

          (candidates ||= []) << name
        end
        return joined if candidates.nil?

        written = written_locals(arms)
        kept = candidates.reject { |name| written.include?(name) }
        return joined if kept.empty?

        joined.with_rejoined_locals(kept.to_h { |name| [name, rejoined(entry.locals[name], joined.locals[name])] })
      end

      # The join of `left` and `right`, the scopes of the two ways a compound test (`x.nil? && cond`) leaves `entry`
      # with one answer. A local that lists values beside an untyped arm, and that one way leaves as it was, holds no
      # more by the other, which only narrowed it.
      def edges(entry, left, right)
        joined = left.join(right)
        kept = joined.locals.filter_map do |name, type|
          before = entry.locals[name]
          next if before.equal?(type) || before == type || UntypedArm.typed_part(before).nil?

          name if left.locals[name] == before || right.locals[name] == before
        end
        return joined if kept.empty?

        joined.with_rejoined_locals(kept.to_h { |name| [name, entry.locals[name]] })
      end

      def rejoined(entry_type, joined_type)
        return entry_type if Type::Combinator.untyped?(entry_type)

        Type::Combinator.union(*(joined_type.members - narrowed_members(entry_type, joined_type)))
      end

      # The values and classes of `joined_type` a test gave the untyped arm: `entry_type`, a union that lists values
      # beside one, does not have them. The class of a listed value may be what an arm mutated that value to
      # (`x << "b"` over `"a"`), so it stays.
      def narrowed_members(entry_type, joined_type)
        classes = nil
        (joined_type.members - entry_type.members).select do |member|
          next true if member.is_a?(Type::Constant)

          member.is_a?(Type::Nominal) && !(classes ||= listed_classes(entry_type)).include?(member.class_name)
        end
      end

      def listed_classes(type)
        type.members.flat_map do |member|
          case member
          when Type::Constant then [member.value.class.name]
          when Type::Dynamic then []
          else MUTABLE_CLASSES
          end
        end
      end

      def listed_candidate?(entry_type, joined_type)
        joined_type.is_a?(Type::Union) && joined_type.members.any?(Type::Dynamic) &&
          UntypedArm.typed_part(entry_type) && narrowed_members(entry_type, joined_type).any?
      end

      def candidate?(entry_type, joined_type)
        Type::Combinator.untyped?(entry_type) &&
          joined_type.is_a?(Type::Union) && joined_type.members.any?(Type::Dynamic)
      end

      def written_locals(arms)
        names = Set.new
        arms.each do |arm|
          Source::NodeWalker.each(arm) do |node|
            names << node.name if CapturedLocals::LOCAL_WRITE_NODES.include?(node.class)
          end
        end
        names
      end
    end
  end
end
