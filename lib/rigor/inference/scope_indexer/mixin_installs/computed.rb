# frozen_string_literal: true

require "prism"

module Rigor
  module Inference
    module ScopeIndexer
      module MixinInstalls
        # Issue #3581 (#3732 fix rounds 2 and 3) — what a call on `self` outside a method body defines under a
        # spelling no literal fixes, as a {MixinInstalls::Reading}:
        #
        # - a `define_method`, `attr_*` or `alias_method` whose name is a literal or the block parameter of an
        #   iterator ({ITERATORS}) over a literal Symbol or String array that the block never reassigns;
        # - a string `class_eval` / `module_eval`: its source, with that block parameter's value put in each hole
        #   (`"def #{n}?"` over `%i[greet]` reads `greet?`, never `greet` and `?`), parsed and read by {Scan} with
        #   `self` the class. A hole that is not that parameter, a source that does not parse, or a statement {Scan}
        #   does not read sets `every`.
        module Computed
          module_function

          STRING_EVALS = %i[class_eval module_eval].freeze
          ITERATORS = %i[each each_with_index each_with_object map flat_map].freeze
          private_constant :STRING_EVALS, :ITERATORS

          # The {MixinInstalls::Reading} of the call `node` (`name`, `arguments` as spelled) on `self` in the body
          # `qualified_prefix` names, or nil when it is no computed definer and no string eval.
          def reading(node, name, arguments, qualified_prefix, root)
            if Scan.definer?(name)
              return nil if Scan.definer_names(name, arguments)

              MixinInstalls.reading_of(iterated_definer_names(name, arguments, node, root))
            elsif STRING_EVALS.include?(name) && node.block.nil? && !arguments.empty?
              string_reading(arguments.first, node, qualified_prefix, root)
            end
          end

          def iterated_definer_names(name, arguments, node, root)
            spelled = Scan.definer_arguments(name, arguments)
            return nil if spelled.empty?

            names = spelled.map do |argument|
              value = MixinInstalls.literal(argument)
              value ? [value] : iterated_names(argument, node, root)
            end
            return nil if names.any?(&:nil?)

            names.flatten.flat_map { |each| Scan.writer_names(name, each) }
          end

          # The literal elements of the array an enclosing iterator walks, when `argument` is that iterator's block
          # parameter and the block never reassigns it.
          def iterated_names(argument, node, root)
            return nil unless argument.is_a?(Prism::LocalVariableReadNode)

            call = iterator_of(argument.name, node, root)
            call && literal_elements(call.receiver)
          end

          def string_reading(argument, node, qualified_prefix, root)
            case argument
            when Prism::StringNode then source_reading([text(argument)], qualified_prefix)
            when Prism::InterpolatedStringNode
              interpolated_reading(flat_parts(argument), node, qualified_prefix, root)
            else MixinInstalls.reading_of(nil)
            end
          end

          def interpolated_reading(parts, node, qualified_prefix, root)
            holes = parts.grep_v(String)
            return source_reading(parts, qualified_prefix) if holes.empty?
            return MixinInstalls.reading_of(nil) unless holes.all?(Prism::LocalVariableReadNode)
            return MixinInstalls.reading_of(nil) unless holes.map(&:name).uniq.size == 1

            values = iterated_names(holes.first, node, root)
            return MixinInstalls.reading_of(nil) if values.nil?

            values.each_with_object(MixinInstalls.new_reading) do |value, reading|
              source = parts.map { |part| part.is_a?(String) ? part : value }
              MixinInstalls.merge(reading, source_reading(source, qualified_prefix))
            end
          end

          def source_reading(strings, qualified_prefix)
            strings = strings.map(&:b) unless joinable?(strings)
            result = Prism.parse(strings.join)
            return MixinInstalls.reading_of(nil) unless result.errors.empty?

            reading = MixinInstalls.new_reading
            context = MixinInstalls::Context.new(params: [].freeze, self_base: true, prefix: qualified_prefix)
            Scan.scan(result.value.statements, context, reading)
            reading
          end

          # Whether the literal parts join as they are: each valid, and every non-ASCII part in one encoding.
          def joinable?(strings)
            strings.all?(&:valid_encoding?) && strings.reject(&:ascii_only?).map(&:encoding).uniq.size <= 1
          end

          # A string literal's text, read as bytes when it is not valid in its encoding (`"\xff def a; end"`), as the
          # refine census reads it, so the read never raises.
          def text(node)
            value = node.unescaped
            value.valid_encoding? ? value : value.b
          end

          # An interpolated string's parts in source order, its nested string literals (a heredoc interpolated into
          # it, as `"\#{<<-"begin;"}"` spells) spliced in: Strings for the literal text, nodes for each other
          # interpolation.
          def flat_parts(node)
            node.parts.flat_map do |part|
              case part
              when Prism::StringNode then [text(part)]
              when Prism::EmbeddedStatementsNode then embedded_parts(part)
              else [part]
              end
            end
          end

          def embedded_parts(part)
            statements = part.statements&.body || []
            inner = statements.first if statements.size == 1
            case inner
            when Prism::StringNode then [text(inner)]
            when Prism::InterpolatedStringNode then flat_parts(inner)
            else [inner || part]
            end
          end

          # The iterator call whose block binds `name` as a parameter, enclosing `node`, unless the block writes it.
          def iterator_of(name, node, root)
            path_to(root, node)&.reverse_each do |ancestor|
              next unless ancestor.is_a?(Prism::CallNode) && ancestor.block.is_a?(Prism::BlockNode)

              parameters = ancestor.block.parameters&.parameters
              next unless parameters

              names = parameters.requireds.filter_map { |parameter| parameter.name if parameter.respond_to?(:name) }
              next unless names.include?(name)

              return ITERATORS.include?(ancestor.name) && !writes?(ancestor.block.body, name) ? ancestor : nil
            end
            nil
          end

          def writes?(node, name)
            return false if node.nil?
            return true if Scan::WRITES.any? { |kind| node.is_a?(kind) } && node.name == name

            node.compact_child_nodes.any? { |child| writes?(child, name) }
          end

          def literal_elements(node)
            return nil unless node.is_a?(Prism::ArrayNode)

            names = node.elements.map { |element| MixinInstalls.literal(element) }
            names.any?(&:nil?) || names.empty? ? nil : names
          end

          # The nodes from `root` down to `node`'s parent.
          def path_to(root, node)
            offset = node.location.start_offset
            path = []
            current = root
            loop do
              child = current.compact_child_nodes.find do |each|
                location = each.location
                location.start_offset <= offset && offset < location.end_offset && !each.equal?(node)
              end
              return path if child.nil?

              path << child
              current = child
            end
          end

          private_class_method :iterated_definer_names, :iterated_names, :string_reading, :interpolated_reading,
                               :source_reading, :joinable?, :text, :flat_parts, :embedded_parts, :iterator_of,
                               :writes?, :literal_elements, :path_to
        end
      end
    end
  end
end
