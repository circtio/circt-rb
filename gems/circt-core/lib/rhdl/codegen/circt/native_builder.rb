# frozen_string_literal: true

require 'digest/sha2'
require 'rhdl/workspace'
require_relative 'ir'
require_relative 'native_core'
require_relative 'verifier'

module RHDL
  module Codegen
    module CIRCT
      # Language adapter for the hardware builder. Ruby executes the generator
      # blocks and sends typed operations in definition order. The native core
      # resolves names and drivers, checks widths, builds state and emits FIRRTL.
      module NativeBuilder
        CONSTRUCTION = 'circt.construction.v2'
        BATCH_SIZE = 32
        BATCH_VALUES = 32_768

        # Both Ruby syntaxes ultimately use the same native typed builder.
        # Check every part of a split build before recording its provenance.
        def self.build(payload)
          verify_construction!(NativeCore.request('build', payload))
        end

        def self.verify_construction!(result)
          return result if result['construction'] == CONSTRUCTION

          raise FrontendError, "Incompatible circt-host. Rebuild with #{CONSTRUCTION} support."
        end
        private_class_method :verify_construction!

        def self.generate_hierarchy(modules, top_name:, sources: nil, roots: {}, latches: [])
          Hierarchy.new(top_name, roots, sources, latches).compile(modules)
        end

        # Generators have already run in child-first order. Pass references
        # by definition index, preserving Ruby object identity without
        # serializing Ruby classes or recursive child structures.
        def self.specialize(definitions, top)
          return if definitions.size == 1

          indices = {}.compare_by_identity
          modules = definitions.each_with_index.map do |definition, index|
            indices[definition] = index
            {
              name: definition.name, generator: definition.component.name,
              parameters: definition.parameters, memory_data: definition.memory_data,
              children: definition.children.transform_values { |child| indices.fetch(child) }
            }
          end
          result = NativeCore.request('specialize', { top: indices.fetch(top), modules: modules })
          names = result.fetch('names')
          definitions.each_with_index { |definition, index| definition.name = names.fetch(index) }
        end

        # Raising uses the operation IDs to recover the original Ruby nodes
        # while formatting the generated source. Keep references in-process.
        def self.for_raising(mod)
          Definition.new(nil, nil).for_raising(mod)
        end

        def self.wrap(native, mod, sources:)
          paths = {}
          result = verify_construction!(native.query('wrap', module: Definition.new(nil, paths).encode(mod)))
          record_sources(result.fetch('files'), sources, paths)
          result
        end

        def self.record_sources(files, sources, paths)
          files.each do |file|
            next if sources.key?(file)

            path = paths.fetch(file)
            sources[file] = Digest::SHA256.file(path).hexdigest if File.file?(path)
          end
        end

        # For large designs send a group of children at a time. Later groups
        # only need the native interface summaries for their direct children.
        # A manually supplied hierarchy can be in any order.
        class Hierarchy
          def initialize(top, roots, sources, latches)
            @top = top.to_s
            @roots = roots
            @sources = sources
            @paths = {} if sources
            @latches = latches
            @interfaces = {}
            @annotations = []
            @body = +''
          end

          def compile(modules)
            split = modules.size > 1 && child_first?(modules)
            group = []
            size = 0
            modules.each do |mod|
              name = mod.name.to_s
              data = Definition.new(@roots[name], @paths).encode(mod)
              group << data
              size += data[:exprs].size + data[:instances].size
              next unless split && (group.size >= BATCH_SIZE || size >= BATCH_VALUES)

              append(group)
              group = []
              size = 0
            end
            return build(modules: group).fetch('firrtl') if @interfaces.empty?

            append(group) unless group.empty?
            header = { names: modules.map { |mod| mod.name.to_s }, annotations: @annotations }
            request(header: header).fetch('header') << @body
          end

          private

          def child_first?(modules)
            seen = {}
            modules.all? do |mod|
              next false unless mod.instances.all? { |inst| seen[inst.module_name.to_s] }

              seen[mod.name.to_s] = true
            end
          end

          def append(modules)
            dependencies = {}
            modules.each do |mod|
              mod[:instances].each do |inst|
                name = inst[:module_name]
                dependencies[name] = @interfaces[name] if @interfaces.key?(name)
              end
            end
            result = build(modules: modules, fragment: true, dependencies: dependencies.values)
            result.fetch('interfaces').each { |iface| @interfaces[iface.fetch('name')] = iface }
            @annotations.concat(result.fetch('annotations'))
            @body << "\n" unless @body.empty?
            @body << result.fetch('body')
          end

          def request(**payload)
            NativeBuilder.build(payload.merge(top: @top))
          rescue ArgumentError => e
            raise FrontendError, e.message
          end

          def build(**payload)
            result = request(**payload)
            result.fetch('latches').each { |label| @latches << label.freeze }
            NativeBuilder.record_sources(result.fetch('files'), @sources, @paths) if @sources
            result
          end
        end
        private_constant :Hierarchy

        class Definition
          def initialize(root, paths)
            @prefixes = RHDL::Workspace.source_prefixes(root)
            @paths = paths
            @ids = {}.compare_by_identity
            @exprs = []
          end

          def for_raising(mod)
            data = encode(mod)
            refs = Array.new(@exprs.size)
            @ids.each_pair { |node, id| refs[id] = node }
            [data, refs]
          end

          def encode(mod)
            {
              name: mod.name.to_s, parameters: parameters(mod.parameters),
              ports: mod.ports.map { |port| port_info(port) },
              nets: mod.nets.map { |net| { name: net.name.to_s, width: width(net) } },
              regs: mod.regs.map { |r| { name: r.name.to_s, width: width(r), preset: decimal(r.initial_value) } },
              assigns: mod.assigns.map { |a| assignment(a) },
              processes: mod.processes.filter_map { |p| process(p) if p.clocked },
              instances: mod.instances.map { |inst| instance(inst) },
              memories: mod.memories.map { |mem| memory(mem) },
              write_ports: mod.write_ports.map { |port| write_port(port) },
              sync_read_ports: mod.sync_read_ports.map { |port| read_port(port) },
              exprs: @exprs
            }
          end

          private

          def width(node)
            bits = node.width
            raise ArgumentError, "Invalid FIRRTL width #{bits.inspect}" unless bits.is_a?(Integer) && bits.positive?

            bits
          end

          # The C API uses decimal strings so even very wide bit patterns
          # survive a round trip through clients with limited integer range.
          def decimal(value)
            value.to_i.to_s unless value.nil?
          end

          def parameters(values)
            return [] unless values

            values.filter_map do |key, value|
              case value
              when Integer then [key.to_s, value.to_s]
              when true, false then [key.to_s, value ? '1' : '0']
              end
            end
          end

          def port_info(port)
            { name: port.name.to_s, width: width(port), direction: port.direction.to_s,
              default: decimal(port.default), aggregate: port.aggregate&.to_s, member: port.member }.compact
          end

          def origin(location)
            path, line = location
            return if path.to_s.empty? || line.to_i < 1

            prefix = @prefixes.find { |dir| path.start_with?(dir) }
            file = prefix ? path.delete_prefix(prefix) : File.basename(path)
            return if file.match?(/[[:cntrl:]\[\]\\]/)

            @paths[file] ||= path if @paths
            [file, line.to_i]
          end

          def assignment(stmt)
            result = { target: stmt.target.to_s, expr: expression(stmt.expr) }
            result[:origin] = origin(stmt.origin) if stmt.origin
            result
          end

          def statements(stmts)
            stmts.map do |stmt|
              case stmt
              when IR::SeqAssign then { assign: assignment(stmt) }
              when IR::If
                { when: { condition: expression(stmt.condition),
                          then: statements(stmt.then_statements), else: statements(stmt.else_statements) } }
              else raise ArgumentError, "Unsupported FIRRTL clocked statement #{stmt.class}"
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
            { name: inst.name.to_s, module_name: inst.module_name.to_s,
              parameters: parameters(inst.parameters), connections: connections }
          end

          def memory(mem)
            data = { name: mem.name.to_s, width: width(mem), depth: mem.depth }
            if mem.initial_data
              data[:initial_data] = Array(mem.initial_data).first(mem.depth).map { |v| v.to_i.to_s }
            end
            data
          end

          def write_port(port)
            { memory: port.memory.to_s, clock: port.clock.to_s, addr: expression(port.addr),
              data: expression(port.data), enable: expression(port.enable) }
          end

          def read_port(port)
            { memory: port.memory.to_s, clock: port.clock.to_s, addr: expression(port.addr),
              data: port.data.to_s, enable: port.enable && expression(port.enable) }
          end

          # Traverse the shared graph iteratively. Sentinels mark unfinished
          # nodes, so accidental cycles are rejected without recursing in Ruby.
          def expression(root)
            return @ids[root] if @ids[root]

            stack = [root]
            until stack.empty?
              node = stack.pop
              if node.equal?(:finish)
                value = stack.pop
                @ids[value] = @exprs.size
                @exprs << operation(value)
                next
              end
              next if @ids[node]
              raise ArgumentError, 'Cyclic expression graph' if @ids.key?(node)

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
              else raise ArgumentError, "Unsupported FIRRTL expression: #{node.class}"
              end
            end
            @ids.fetch(root)
          end

          def operation(node)
            bits = width(node)
            case node
            when IR::Literal then { literal: [bits, node.value.to_i.to_s] }
            when IR::Signal then { signal: [bits, node.name.to_s] }
            when IR::UnaryOp then { unary: [bits, node.op.to_s, @ids.fetch(node.operand)] }
            when IR::BinaryOp
              kind = node.infer_operands ? :infix : :binary
              { kind => [bits, node.op.to_s, @ids.fetch(node.left), @ids.fetch(node.right)] }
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
        private_constant :Definition
      end
    end
  end
end
