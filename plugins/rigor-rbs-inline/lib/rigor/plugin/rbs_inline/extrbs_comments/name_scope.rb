# frozen_string_literal: true

module Rigor
  module Plugin
    class RbsInline < Base
      module ExtrbsComments
        # Whether the type names an RBS type mentions resolve where the member is declared, read at synthesis time
        # without the project's environment: RBS core, plus the classes and modules the file itself declares, looked
        # up through the member's lexical nesting as RBS looks up a relative name, plus the enclosing declarations'
        # type parameters.
        #
        # A plain payload is gated on its lowercase alias and `_Interface` names only ({#resolves?}): a capitalised
        # class name is left to RBS, which resolves it in the declaring namespace exactly as for the `@rbs` line,
        # and a name declared in another file is the common case. A refinement's erasure is gated on every name
        # ({#resolves?} with `classes: true}`), because the refinement beside it resolves its class names from the
        # top level (#3795) and the two must not name different classes.
        class NameScope
          attr_reader :variables

          # @param nesting — the absolute names (`"Outer::User"`) of the enclosing declarations, outermost first.
          # @param declared — every absolute class / module name the file declares.
          def initialize(nesting:, declared:, variables:)
            @nesting = nesting
            @declared = declared
            @variables = variables
          end

          def resolves?(type, classes: false)
            each_name(type).all? { |name| (name.class? && !classes) || resolvable?(name) }
          end

          # True when the type names a class by a relative name, which an annotation would resolve from the top
          # level rather than where the member is declared (#3795).
          def relative_class?(type)
            each_name(type).any? { |name| name.class? && !name.absolute? }
          end

          # RBS core, loaded once per process: the class, interface and alias declarations a bare name may mean.
          def self.core
            @core ||= begin
              env = ::RBS::Environment.from_loader(::RBS::EnvironmentLoader.new)
              names = env.class_decls.keys + env.interface_decls.keys + env.type_alias_decls.keys
              names.to_set { |name| name.to_s.delete_prefix("::") }.freeze
            end
          rescue ::StandardError
            @core = Set.new.freeze
          end

          private

          def each_name(type, names = [])
            names << type.name if type.respond_to?(:name) && type.name.is_a?(::RBS::TypeName)
            type.each_type { |inner| each_name(inner, names) } if type.respond_to?(:each_type)
            names
          end

          def resolvable?(type_name)
            written = type_name.to_s
            return known?(written.delete_prefix("::")) if type_name.absolute?

            prefixes = @nesting.reverse + [nil]
            prefixes.any? { |prefix| known?(prefix ? "#{prefix}::#{written}" : written) }
          end

          def known?(name)
            @declared.include?(name) || self.class.core.include?(name)
          end
        end
      end
    end
  end
end
