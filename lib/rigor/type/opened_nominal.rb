# frozen_string_literal: true

require_relative "nominal"

module Rigor
  module Type
    # Issue #3847 — `Nominal[C]` for a value whose singleton class may hold methods `C` does not declare: the result
    # of `o.extend(M)`, or of a `tap` whose block extends its parameter (`Inference::SingletonOpenedResult`). It is a
    # `Nominal` in every respect, so dispatch, arity and argument checks, acceptance and erasure read it as `C` and
    # `C`'s own methods stay precise; only the rules that would prove a name absent (`call.undefined-method` and the
    # interface-argument check through `UndefinedMethod.reports_call?`) withhold on it.
    #
    # Prints as `C`, the class a user wrote. Not equal to the plain `Nominal[C]` (see `Nominal#==`), so a union that
    # joins the two keeps both arms. Construct via `Rigor::Type::Combinator.singleton_opened`.
    class OpenedNominal < Nominal
      def inspect
        "#<Rigor::Type::OpenedNominal #{describe(:short)}>"
      end
    end
  end
end
