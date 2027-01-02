# frozen_string_literal: true

require 'rhdl/codegen/circt/ir'

module RHDL
  module Codegen
    module CIRCT
      module Raise
        # Send the native raising analysis only the topology it needs. Keep
        # original nodes in Ruby so formatting can reuse shared expressions,
        # parameters, source locations and memory images without copying them.
        class Projection
          def initialize
            @ids = {}.compare_by_identity
            @exprs = []
            @nodes = []
          end

          def capture(mod)
            graph = {
              name: mod.name.to_s,
              ports: mod.ports.map { |p| signal(p).merge(direction: p.direction) },
              nets: mod.nets.map { |n| signal(n) },
              regs: mod.regs.map { |r| signal(r) },
              assigns: mod.assigns.map { |a| assignment(a) },
              processes: mod.processes.filter_map { |p| process(p) if p.clocked },
              instances: mod.instances.map { |i| instance(i) },
              memories: mod.memories.map { |m| signal(m).merge(depth: m.depth) },
              write_ports: mod.write_ports.map { |p| write_port(p) },
              sync_read_ports: mod.sync_read_ports.map { |p| read_port(p) },
              exprs: @exprs
            }
            [graph, @nodes]
          end

          private

          def signal(value)
            { name: value.name.to_s, width: value.width }
          end

          def assignment(stmt)
            { target: stmt.target.to_s, expr: expression(stmt.expr) }
          end

          def statements(stmts)
            stmts.map do |stmt|
              case stmt
              when IR::SeqAssign then { assign: assignment(stmt) }
              when IR::If
                { when: { condition: expression(stmt.condition),
                          then: statements(stmt.then_statements), else: statements(stmt.else_statements) } }
              else raise ArgumentError, "Unsupported projected statement #{stmt.class}"
              end
            end
          end

          def process(proc)
            { clock: proc.clock&.to_s, reset: proc.reset&.to_s, reset_kind: proc.reset_kind,
              reset_active_low: proc.reset_active_low,
              reset_values: proc.reset_values.transform_values { |v| v.to_i.to_s },
              statements: statements(proc.statements) }
          end

          def instance(inst)
            connections = {}
            inst.connections.each do |conn|
              value = conn.signal
              next if value.nil?

              connections[conn.port_name.to_s] = value.is_a?(IR::Expr) ? expression(value) : value.to_s
            end
            { name: inst.name.to_s, module_name: inst.module_name.to_s, connections: connections }
          end

          def write_port(port)
            { memory: port.memory.to_s, clock: port.clock.to_s, addr: expression(port.addr),
              data: expression(port.data), enable: expression(port.enable) }
          end

          def read_port(port)
            { memory: port.memory.to_s, clock: port.clock.to_s, addr: expression(port.addr),
              data: port.data.to_s, enable: port.enable && expression(port.enable) }
          end

          # Project a shared DAG in dependency order, independent of the
          # Ruby call stack. A pending ID denotes an active ancestor.
          def expression(root)
            return @ids[root] if @ids[root]

            stack = [root]
            until stack.empty?
              node = stack.pop
              if node.equal?(:finish)
                value = stack.pop
                @ids[value] = @nodes.size
                @nodes << value
                @exprs << operation(value)
                next
              end
              next if @ids[node]
              raise ArgumentError, 'Cyclic projected expression graph' if @ids.key?(node)

              @ids[node] = nil
              stack << node << :finish
              case node
              when IR::Literal, IR::Signal then next
              when IR::UnaryOp then stack << node.operand
              when IR::BinaryOp then stack << node.right << node.left
              when IR::Mux then stack << node.when_false << node.when_true << node.condition
              when IR::Slice then stack << node.base
              when IR::Concat then node.parts.reverse_each { |part| stack << part }
              when IR::Resize then stack << node.expr
              when IR::MemoryRead then stack << node.addr
              when IR::Case
                stack << node.default if node.default
                stack.concat(node.cases.values) << node.selector
              else raise ArgumentError, "Unsupported projected expression #{node.class}"
              end
            end
            @ids.fetch(root)
          end

          def operation(node)
            bits = node.width
            case node
            when IR::Literal then { literal: [bits, node.value.to_i.to_s] }
            when IR::Signal then { signal: [bits, node.name.to_s] }
            when IR::UnaryOp then { unary: [bits, node.op.to_s, @ids.fetch(node.operand)] }
            when IR::BinaryOp then { binary: [bits, node.op.to_s, @ids.fetch(node.left), @ids.fetch(node.right)] }
            when IR::Mux
              { mux: [bits, @ids.fetch(node.condition), @ids.fetch(node.when_true), @ids.fetch(node.when_false)] }
            when IR::Slice
              range = node.range
              low = [range.begin, range.end - (range.exclude_end? ? 1 : 0)].min
              { slice: [bits, @ids.fetch(node.base), low] }
            when IR::Concat then { concat: [bits, node.parts.map { |part| @ids.fetch(part) }] }
            when IR::Resize then { resize: [bits, @ids.fetch(node.expr)] }
            when IR::MemoryRead then { memory_read: [bits, node.memory.to_s, @ids.fetch(node.addr)] }
            when IR::Case
              cases = node.cases.map { |keys, arm| [Array(keys).map { |key| key.to_i.to_s }, @ids.fetch(arm)] }
              { case: [bits, @ids.fetch(node.selector), cases, @ids[node.default]] }
            end
          end
        end
        private_constant :Projection
      end
    end
  end
end
