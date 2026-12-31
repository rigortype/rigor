# frozen_string_literal: true

require "prism"

require_relative "../../environment/member_consistency"
require_relative "../../source/node_children"
require_relative "../../type"

module Rigor
  module Analysis
    module CheckRules
      # Issue #4239 — when `call.argument-type-mismatch` may report an argument made of class objects, alone or
      # beside `Dynamic` members, that its parameter refuses in part.
      #
      # A class-object type is an upper bound: `singleton(Numeric)` holds `Integer` too, and narrowing does not read
      # every test a program makes of such a value (`unless c == String`, `[Integer, Float].include?(c)`,
      # `c.name == "Integer"`, a stored `ok = c == Integer`). So where some member of the argument may still be a
      # class the parameter takes ({.partial_refusal?}), the report is made only on a **direct flow** ({#direct?}),
      # where the file's syntax shows that nothing but the call read the value. Everything else is withheld. A
      # refusal no class at or below any member can escape is reported wherever it is.
      #
      # The census is per file and by name: one walk, run the first time such a mismatch asks, counts each local's
      # reads and writes in the body it belongs to. A body is a `def`, a `class` / `module` / `class << x` body or
      # the program; a block or lambda shares the body it is written in, and a block parameter that shadows a local
      # is counted with it.
      class ClassObjectFlow
        # Core and stdlib names RBS declares as separate classes and Ruby binds to one object, one list per object.
        # Two names under {ERRNO} may be one too: which share an errno, and so a class, depends on the platform
        # (`Errno::EAGAIN` and `Errno::EWOULDBLOCK` nearly everywhere). `class_object_flow_names_spec.rb` groups the
        # loadable names by object and fails on a pair {.one_object?} misses.
        ONE_OBJECT_NAMES = [
          %w[Net::HTTPServerException Net::HTTPClientException].freeze,
          %w[OpenSSL::PKey::PKeyError OpenSSL::PKey::DHError OpenSSL::PKey::DSAError OpenSSL::PKey::ECError
             OpenSSL::PKey::RSAError].freeze,
          %w[JSON::State JSON::Ext::Generator::State].freeze
        ].freeze
        ERRNO = "Errno::"
        # A call under one of these names can read or write any local of its body through a `Binding` or a String.
        OPAQUE_CALLS = %i[binding eval instance_eval class_eval module_eval].freeze
        LOCAL_READS = [Prism::LocalVariableReadNode, Prism::ItLocalVariableReadNode].freeze
        VARIABLE_READS = [
          *LOCAL_READS, Prism::InstanceVariableReadNode, Prism::ClassVariableReadNode, Prism::GlobalVariableReadNode
        ].freeze
        # The writes of a local that are not a `c = value` statement: a multiple-assignment, `for`, `rescue =>` or
        # pattern target, and the operator writes, which read the local too.
        OTHER_WRITES = [
          Prism::LocalVariableTargetNode, Prism::LocalVariableOperatorWriteNode, Prism::LocalVariableOrWriteNode,
          Prism::LocalVariableAndWriteNode
        ].freeze
        # The operator writes of a variable, whose value is the variable's own or one computed from it.
        VARIABLE_COMPOUND_WRITES = [
          Prism::LocalVariableOperatorWriteNode, Prism::LocalVariableOrWriteNode, Prism::LocalVariableAndWriteNode,
          Prism::InstanceVariableOperatorWriteNode, Prism::InstanceVariableOrWriteNode,
          Prism::InstanceVariableAndWriteNode, Prism::ClassVariableOperatorWriteNode, Prism::ClassVariableOrWriteNode,
          Prism::ClassVariableAndWriteNode, Prism::GlobalVariableOperatorWriteNode, Prism::GlobalVariableOrWriteNode,
          Prism::GlobalVariableAndWriteNode
        ].freeze
        CONDITIONALS = [Prism::IfNode, Prism::UnlessNode, Prism::WhileNode, Prism::UntilNode].freeze
        NO_WRITES = [].freeze
        private_constant :ONE_OBJECT_NAMES, :ERRNO, :OPAQUE_CALLS, :LOCAL_READS, :VARIABLE_READS, :OTHER_WRITES,
                         :VARIABLE_COMPOUND_WRITES, :CONDITIONALS, :NO_WRITES

        # One body's locals: how many reads each name has, whether each write of it is a plain one
        # ({ClassObjectFlow#plain_write?}), the last place each is written and the start of each modifier
        # statement with the span of its condition ({ClassObjectFlow#settled_since?}), and whether the body holds an
        # {OPAQUE_CALLS} call or a bare `super`. `ensures` holds the span of each `ensure` clause.
        Body = Struct.new(:reads, :writes, :last_writes, :modifiers, :ensures, :opaque)
        private_constant :Body

        # True when `actual`, the refused argument's type, is made of class objects and `Dynamic` members, at least
        # one a class object, and some member may still be a class the parameter takes: a `Dynamic` member, or a class
        # object not provably disjoint from some class in `parameter_classes`, the names of every `singleton(P)` the
        # parameter names across its overloads. A parameter that names none refuses every class object, which is not
        # partial.
        def self.partial_refusal?(actual, parameter_classes, environment)
          members = actual.is_a?(Type::Union) ? actual.members : [actual]
          members, others = members.partition { |member| member.is_a?(Type::Singleton) }
          return false if members.empty? || parameter_classes.empty?
          return false unless others.all?(Type::Dynamic)
          return true unless others.empty?

          loader = environment&.rbs_loader
          proof = loader && Environment::MemberConsistency::RbsProof.new(loader)
          members.any? do |member|
            parameter_classes.any? { |name| !provably_disjoint?(member.class_name, name, loader, proof) }
          end
        end

        # True when Ruby may bind the two names to one class object although RBS declares each on its own.
        def self.one_object?(left, right)
          return true if left.start_with?(ERRNO) && right.start_with?(ERRNO)

          ONE_OBJECT_NAMES.any? { |names| names.include?(left) && names.include?(right) }
        end

        # No class object can be at or below both classes: each, an RBS class alias read as its target, is a class
        # Ruby core or the stdlib declares, with an RBS chain that agrees with Ruby's
        # ({Environment::MemberConsistency::RbsProof}), neither chain holds the other, and no name on one chain may
        # be one object with another name on the other ({.one_object?}: `IO::EAGAINWaitReadable` is below
        # `Errno::EAGAIN`, which is `Errno::EWOULDBLOCK`). A module, a project or gem class and an unresolved name
        # are never proven. ADR-140's class row asks the same proof, of core classes alone
        # ({Inference::MethodDispatcher::ParamOverlap}).
        def self.provably_disjoint?(left, right, loader, proof)
          return false if proof.nil?

          left = unaliased(left, loader)
          right = unaliased(right, loader)
          left_ancestors = proof.class_ancestors(left)
          right_ancestors = proof.class_ancestors(right)
          return false if left_ancestors.nil? || right_ancestors.nil?
          return false if left_ancestors.include?(right) || right_ancestors.include?(left)

          left_ancestors.none? do |above_left|
            right_ancestors.any? { |above_right| above_left != above_right && one_object?(above_left, above_right) }
          end
        end

        # The class `name` stands for, without a leading `::`: an RBS class alias (`Mutex` is `Thread::Mutex`) reads
        # as its target, which heads the alias's ancestors. A name RBS has no ancestors for is kept. Where a signature
        # prepends a module (`did_you_mean` on `KeyError`, `NameError`, `LoadError`) the module heads them, and
        # {.provably_disjoint?} proves nothing of the class.
        def self.unaliased(name, loader)
          loader.ancestor_names_for(name).first || name
        end
        private_class_method :unaliased

        def initialize(root)
          @root = root
          @bodies = nil
        end

        # Whether `argument` reaches its call by a direct flow. Read without its parentheses, an argument that is a
        # variable read is one when it reads a local that, in the body it belongs to, has this argument as its only
        # read and at most one write, that write being a plain one ({#plain_write?}), in a body that neither calls one
        # of {OPAQUE_CALLS} nor holds a bare `super`. An instance, class or global variable (which the census holds no
        # body for) is not. Any other argument is one when no variable read is in its result position
        # ({#result_nodes}, {#variable_result?}).
        def direct?(argument)
          node = unwrap(argument)
          return result_nodes(node).none? { |result| variable_result?(result) } unless variable_read?(node)

          body = bodies[node]
          return false if body.nil? || body.opaque

          name = local_name(node)
          writes = body.writes.fetch(name, NO_WRITES)
          body.reads[name] == 1 && writes.size <= 1 && writes.all?
        end

        # Issue #4360 — whether the local `read` reads, reached past a guard at `offset`, still holds the value the
        # guard tested. True when every write of the name in the body comes before the guard, and is made in the frame
        # that owns the variable: control that goes back to such a write (a loop, `redo`, `retry`) passes the guard
        # again. The guard of a modifier counts as placed where its statement starts. A write in a block or lambda of
        # a variable from outside it may run at any time, and so may one through an {OPAQUE_CALLS} call. An `ensure`
        # clause also runs where a guard before it failed and left the `begin`, so only a guard in the clause counts.
        def settled_since?(read, offset)
          body = bodies[read]
          return false if body.nil? || body.opaque
          return false if body.ensures.any? { |span| span.cover?(read.location.start_offset) && !span.cover?(offset) }

          starts = body.modifiers.filter_map { |start, condition| start if condition.cover?(offset) }
          body.last_writes.fetch(read.name, 0) <= (starts.min || offset)
        end

        private

        # Each local read of the file, by identity, with the {Body} it is counted in.
        def bodies
          return @bodies if @bodies

          @bodies = {}.compare_by_identity
          walk(@root) unless @root.nil?
          @bodies
        end

        # Each pending entry is a node, the {Body} it is counted in, and `void`: true for a statement another
        # statement follows, whose value nothing reads.
        def walk(root)
          pending = [[root, new_body, false]]
          until pending.empty?
            node, body, void = pending.pop
            record(node, body, void)
            queue_children(node, body, pending)
          end
        end

        def queue_children(node, body, pending)
          outer, inner = opened_body(node)
          if outer
            opened = new_body
            outer.each { |child| pending << [child, body, false] if child }
            inner.each { |child| pending << [child, opened, false] if child }
          elsif node.is_a?(Prism::StatementsNode)
            last = node.body.size - 1
            node.body.each_with_index { |child, index| pending << [child, body, index < last] }
          else
            node.rigor_each_child { |child| pending << [child, body, false] }
          end
        end

        def new_body = Body.new(Hash.new(0), {}, {}, [], [], false)

        # For a node that opens a body, its children evaluated in the body it is written in (a `def`'s receiver, a
        # class's superclass, the object of a `class << x`), then those of the body it opens. Nil for any other.
        def opened_body(node)
          case node
          when Prism::DefNode then [[node.receiver], [node.parameters, node.body]]
          when Prism::ClassNode then [[node.constant_path, node.superclass], [node.body]]
          when Prism::ModuleNode then [[node.constant_path], [node.body]]
          when Prism::SingletonClassNode then [[node.expression], [node.body]]
          end
        end

        def record(node, body, void)
          case node
          when *CONDITIONALS then record_modifier(node, body)
          when Prism::EnsureNode then body.ensures << (node.location.start_offset...node.location.end_offset)
          when Prism::LocalVariableWriteNode, *OTHER_WRITES then record_last_write(node, body)
          end
          case node
          when *LOCAL_READS
            body.reads[local_name(node)] += 1
            @bodies[node] = body
          when Prism::LocalVariableWriteNode then (body.writes[node.name] ||= []) << plain_write?(node, void)
          when *OTHER_WRITES then (body.writes[node.name] ||= []) << false
          when Prism::CallNode then body.opaque = true if OPAQUE_CALLS.include?(node.name)
          when Prism::ForwardingSuperNode then body.opaque = true
          end
        end

        def record_modifier(node, body)
          start = node.location.start_offset
          condition = node.predicate.location
          return if node.statements.nil? || node.statements.location.start_offset > condition.start_offset

          body.modifiers << [start, condition.start_offset...condition.end_offset]
        end

        def record_last_write(node, body)
          place = node.depth.zero? ? node.location.start_offset : Float::INFINITY
          body.last_writes[node.name] = [body.last_writes.fetch(node.name, 0), place].max
        end

        # A `c = value` statement that hands its value to the local alone: nothing reads the statement's own value,
        # and no result of `value` is a variable read or a write whose target holds it too (`c = d`, `c = d || K`,
        # `d = c = v`, `c = @k = v`).
        def plain_write?(node, void)
          return false unless void

          result_nodes(node.value).none? { |result| variable_read?(result) || write?(result) }
        end

        # The nodes `node`'s own value can be: it is read through parentheses, a ternary, `if` / `unless`, `case`,
        # `&&`, `||` and `begin` / `rescue` ({#result_positions}). A call is not read into.
        def result_nodes(node)
          pending = [node]
          found = []
          until pending.empty?
            node = pending.pop
            next if node.nil?

            inner = result_positions(node)
            inner ? pending.concat(inner) : found << node
          end
          found
        end

        # The children one of which gives `node` its value, a nil for an arm it does not have, or nil for a node
        # whose value is its own.
        def result_positions(node)
          case node
          when Prism::ParenthesesNode then [node.body]
          when Prism::StatementsNode then [node.body.last]
          when Prism::ElseNode then [node.statements]
          when Prism::AndNode, Prism::OrNode then [node.left, node.right]
          when Prism::RescueModifierNode then [node.expression, node.rescue_expression]
          else branch_result_positions(node)
          end
        end

        def branch_result_positions(node)
          case node
          when Prism::IfNode, Prism::RescueNode then [node.statements, node.subsequent]
          when Prism::UnlessNode then [node.statements, node.else_clause]
          when Prism::CaseNode, Prism::CaseMatchNode then [node.else_clause, *node.conditions.map(&:statements)]
          when Prism::BeginNode then [node.statements, node.rescue_clause, node.else_clause]
          end
        end

        # Whether `result`, one of an argument's {#result_nodes}, reads a variable: a variable read, an operator write
        # of a variable, or another write of a value with such a result (`x = d`).
        def variable_result?(result)
          return true if variable_read?(result) || VARIABLE_COMPOUND_WRITES.any? { |kind| result.is_a?(kind) }

          write?(result) && result.respond_to?(:value) &&
            result_nodes(result.value).any? { |inner| variable_result?(inner) }
        end

        def variable_read?(node) = VARIABLE_READS.any? { |kind| node.is_a?(kind) }

        def write?(node)
          node.class.name.end_with?("WriteNode") || (node.is_a?(Prism::CallNode) && node.attribute_write?)
        end

        def local_name(node)
          node.is_a?(Prism::ItLocalVariableReadNode) ? :it : node.name
        end

        # `node` without the parentheses around one expression.
        def unwrap(node)
          while node.is_a?(Prism::ParenthesesNode) && node.body.is_a?(Prism::StatementsNode) && node.body.body.size == 1
            node = node.body.body.first
          end
          node
        end
      end
    end
  end
end
