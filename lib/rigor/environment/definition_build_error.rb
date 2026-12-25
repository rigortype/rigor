# frozen_string_literal: true

module Rigor
  class Environment
    # Issue #4147 — which `RBS::DefinitionBuilder` errors Rigor explains in its own words, and what it quotes
    # from RBS for every other one. The `rbs.coverage.definition-build-failed` row and the loader's stderr note
    # both read this, so they agree on whether a failure is a duplicate declaration.
    #
    # A closed list, so that an error class this code has never seen is quoted rather than guessed at.
    module DefinitionBuildError
      # The errors that mean one thing is declared twice: a method in a class, a method in an interface, a
      # top-level declaration. rbs's two duplicated-variable errors are duplicates too, but have advice of
      # their own below.
      DUPLICATE_DECLARATIONS = %w[
        DuplicatedMethodDefinitionError
        DuplicatedInterfaceMethodDefinitionError
        DuplicatedDeclarationError
      ].freeze

      # The errors {Analysis::Runner::DiagnosticAggregator} has a sentence of its own for. `NoTypeFoundError`
      # is not listed: its sentence needs the unresolved-name detail, so it counts only when the tuple has one.
      OWN_ADVICE = %w[
        GenericParameterMismatchError
        InstanceVariableDuplicationError
        ClassInstanceVariableDuplicationError
        SuperclassMismatchError
        NoSuperclassFoundError
        InvalidTypeApplicationError
      ].freeze

      # RBS starts its messages with `name:line:column...line:column: `, or `*` for a missing position.
      LOCATION_PREFIX = /\A.*?:(?:\d+|\*):(?:\d+|\*)\.\.\.(?:\d+|\*):(?:\d+|\*): /
      # What is left of a message must hold no further position, object address or absolute path.
      UNSTABLE_TEXT = %r{:\d+:\d+\.\.\.|\#<|(?:\A|[\s`'"(\[=])(?:/|[A-Za-z]:[\\/])\S}

      class << self
        # Whether the failure is explained by quoting RBS rather than by a sentence of Rigor's.
        def quoted?(error_class, unresolved)
          return false if unresolved

          name = error_class.to_s.split("::").last
          !DUPLICATE_DECLARATIONS.include?(name) && !OWN_ADVICE.include?(name)
        end

        # The first line of RBS's message without its position, or nil when it cannot be made to read the same
        # on every run. The environment cache drops positions (#696), so a kept position would differ between a
        # cold run and a warm one.
        def stable_message(error)
          text = error.message.to_s.lines.first.to_s.strip.sub(LOCATION_PREFIX, "")
          text.empty? || UNSTABLE_TEXT.match?(text) ? nil : text
        rescue ::RBS::BaseError, StandardError
          nil
        end
      end
    end
  end
end
