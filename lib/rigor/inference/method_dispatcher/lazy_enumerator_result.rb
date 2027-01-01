# frozen_string_literal: true

require "rbs"
require_relative "../../type"

module Rigor
  module Inference
    module MethodDispatcher
      # Issue #3800 — what a call on a lazy enumerator answers where the signature it dispatched to speaks for every
      # enumerable. CRuby builds the enumerator a method returns through `rb_enumeratorize`, which hands a lazy
      # receiver an `Enumerator::Lazy` (`lazy.each_slice(2)`, `lazy.each_with_index`, `lazy.to_enum`,
      # `lazy.chunk_while { }`), while `Enumerable`, `Enumerator` and `Kernel` declare `Enumerator[X, R]`. Read as
      # declared, the block of a following `.map { }` runs inside the call and answers an `Array`, so a flow rule
      # reads the block's writes too early and `.force` reports on a correct program.
      #
      # {.lift} rewrites the two eager returns a lazy receiver does not answer, for one overload the return path of
      # {RbsDispatch} reached:
      #
      # - a return declared `Enumerator[X, R]` answers `Enumerator::Lazy[X, R]`;
      # - `zip`'s return declared `Array[T]` answers `Enumerator::Lazy[T]`. With a block `zip` runs it from inside the
      #   call and answers `nil`, which is what its block overloads declare, so an `Array` is the blockless form's.
      #
      # The test is the return the overload spells, before any type variable is bound. An `Enumerator` that reaches
      # the answer through one is a value the program made, and stays what it is: a block's result
      # (`lazy.then { |l| l.eager }`), the receiver's element (`[[1].each].lazy.first`) or an argument
      # (`lazy.each_with_object([1].each) { }`).
      #
      # Three calls are left as declared:
      #
      # - on a receiver that does not dispatch as an instance of `Enumerator::Lazy` itself: a subclass may define
      #   any of these, and the class object is no enumerator;
      # - of a method `Enumerator::Lazy` declares itself, whose declaration says what it means, and of `eager`, which
      #   answers a plain `Enumerator` and which rbs 3.x leaves to a module of Rigor's overlay (#4111);
      # - of a method a project, gem or collection signature wrote whole
      #   ({Environment::ReceiverSurface#instance_method_declared_outside_core?}). Only CRuby's own methods are known
      #   to build their enumerator through `rb_enumeratorize`; `def snapshot = to_a.each` answers a plain one.
      module LazyEnumeratorResult
        LAZY = "Enumerator::Lazy"
        private_constant :LAZY

        class << self
          # `returned` as the call on a lazy receiver answers it, or `returned` itself for any other call.
          #
          # @param returned — what `method_type`'s return translated to.
          # @param method_type — the overload the call reached.
          # @param resolved — the return path's `RbsDispatch::Resolved`.
          def lift(returned, method_type, resolved)
            return returned unless resolved.kind == :instance && resolved.class_name.to_s == LAZY
            return returned unless returned.is_a?(Type::Nominal)

            case declared_class(method_type)
            when "Enumerator" then core_method?(resolved) ? lazy_of(returned.type_args) : returned
            when "Array"
              resolved.method_name == :zip && core_method?(resolved) ? lazy_of(returned.type_args.first(1)) : returned
            else returned
            end
          end

          private

          # The class the overload spells as its return, or nil for any other spelling: a type variable, `self`, a
          # union, an alias.
          def declared_class(method_type)
            declared = method_type.type.return_type
            declared.is_a?(RBS::Types::ClassInstance) ? declared.name.to_s.delete_prefix("::") : nil
          end

          def core_method?(resolved)
            definition = resolved.definition
            return false if resolved.method_name == :eager || definition.defined_in.to_s.delete_prefix("::") == LAZY

            !resolved.environment.rbs_loader.instance_method_declared_outside_core?(LAZY, resolved.method_name)
          end

          def lazy_of(type_args)
            Type::Combinator.nominal_of(LAZY, type_args: type_args)
          end
        end
      end
    end
  end
end
