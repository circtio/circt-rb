# frozen_string_literal: true

require 'fileutils'
require_relative 'ir'
require_relative 'primitives'
require_relative 'toposort'
require 'rhdl/codegen/circt/design'
require_relative 'bit_vectors'
require_relative 'synthesis'

module RHDL
  module Codegen
    module Netlist
      # Connect CIRCT Synth gates and state cells to the test bench's nets.
      class Lower
        include BitVectors
        Ops = CIRCT::IR

        def self.from_components(components, name: 'design')
          new(components, name: name).lower
        end

        def initialize(components, name:)
          if components.is_a?(CIRCT::Design)
            @design = components
          else
            @components = components
          end
          @name = name
          @ir = IR.new(name: name)
          @net_map = {}
        end

        def lower
          @primitives = {}
          if @design
            lower_design(@design, standalone_ports(@design))
          else
            build_net_map
            @components.each do |component|
              lower_design(CIRCT::Design.compile_instance(component), wired_signals(component))
            end
          end
          @ir.set_schedule(Toposort.schedule(@ir.gates))
          dump_netlist if ENV.fetch('RHDL_DUMP_NETLIST', '0') == '1'
          @ir
        end

        private

        def dump_netlist
          FileUtils.mkdir_p('tmp/netlists')
          File.write("tmp/netlists/#{@name}.json", @ir.to_json)
        end

        def wires
          @components.flat_map do |component|
            component.inputs.values + component.outputs.values + component.internal_signals.values
          end
        end

        def build_net_map
          wire_bits = {}
          index = 0

          wires.each do |wire|
            wire.width.times do |bit|
              wire_bits[[wire, bit]] = index
              index += 1
            end
          end

          parent = Array.new(index) { |i| i }

          find = lambda do |i|
            while parent[i] != i
              parent[i] = parent[parent[i]]
              i = parent[i]
            end
            i
          end

          union = lambda do |a, b|
            ra = find.call(a)
            rb = find.call(b)
            parent[rb] = ra unless ra == rb
          end

          wires.each do |wire|
            next unless wire.driver

            wire.width.times do |bit|
              source = wire_bits[[wire.driver, bit]]
              dest = wire_bits[[wire, bit]]
              next unless source && dest

              union.call(dest, source)
            end
          end

          root_to_net = {}
          wire_bits.each do |(wire, bit), node|
            root = find.call(node)
            root_to_net[root] ||= @ir.new_net
            @net_map[[wire, bit]] = root_to_net[root]
          end

          @components.each do |component|
            component.inputs.each do |name, wire|
              @ir.add_input("#{component.name}.#{name}", map_bus(wire))
            end
            component.outputs.each do |name, wire|
              @ir.add_output("#{component.name}.#{name}", map_bus(wire))
            end
          end
        end

        def map_bus(wire)
          (0...wire.width).map { |bit| @net_map[[wire, bit]] }
        end

        def wired_signals(component)
          signals = {}
          [component.inputs, component.outputs, component.internal_signals].each do |wires|
            wires.each { |name, wire| signals[name.to_s] = map_bus(wire) }
          end
          signals
        end

        # A standalone design has no Ruby wires. Expose its bound top ports
        # and allocate each bus directly from the CIRCT types.
        def standalone_ports(design)
          design.interface.to_h do |port|
            name = "#{design.top_name}.#{port.name}"
            bits = Array.new(port.width) { @ir.new_net }
            case port.direction.to_s
            when 'in' then @ir.add_input(name, bits)
            when 'out' then @ir.add_output(name, bits)
            else raise ArgumentError, "Unsupported CIRCT port direction for #{name}"
            end
            [port.name.to_s, bits]
          end
        end

        def lower_design(design, signals)
          if design.external_state_modules.any?
            names = design.external_state_modules.join(', ')
            raise ArgumentError, "Unsupported component with state updated outside CIRCT: #{names}"
          end

          mod = Synthesis.lower(design)
          @signals = signals
          @expressions = {}.compare_by_identity
          (mod.nets + mod.regs).each do |wire|
            @signals[wire.name.to_s] ||= Array.new(wire.width) { @ir.new_net }
          end
          mod.assigns.each do |assign|
            @signals[assign.target.to_s] ||= Array.new(assign.expr.width) { @ir.new_net }
          end
          allocate_memories(mod)
          @latch_complements = {}
          mod.assigns.each do |assign|
            expr = assign.expr
            next unless expr.is_a?(Ops::UnaryOp) && expr.op.to_sym == :~ && expr.operand.is_a?(Ops::Signal)

            @latch_complements[expr.operand.name.to_s] = assign
          end
          latched = {}
          mod.assigns.each do |assign|
            next unless infer_latch(assign.target.to_s, assign.expr, signal(assign.target))

            latched[assign] = true
            latched[@latch_complements[assign.target.to_s]] = true
          end
          mod.assigns.each do |assign|
            next if latched[assign]

            targets = signal(assign.target)

            connect(targets, expression(assign.expr, outputs: targets))
          end
          presets = mod.regs.to_h { |reg| [reg.name.to_s, reg.initial_value] }
          mod.processes.each { |process| lower_process(process, presets) }
          lower_memory_ports(mod)
        end

        def signal(name)
          @signals.fetch(name.to_s) { raise ArgumentError, "Unresolved CIRCT net #{name.inspect}" }
        end

        def connect(targets, sources)
          sources = resize(sources, targets.size)
          targets.each_with_index do |target, i|
            @ir.add_gate(type: :buf, inputs: [sources[i]], output: target) unless target == sources[i]
          end
        end

        # Lower reset-priority feedback as storage, never a combinational loop.
        def infer_latch(name, expr, targets)
          return false unless targets.one? && expr.is_a?(Ops::Mux)

          hold = ->(node) { node.is_a?(Ops::Signal) && node.name.to_s == name }
          return false unless hold.call(expr.when_false)

          set, reset = latch_controls(expr.when_true, hold)
          return false unless set && reset

          complement = @latch_complements[name]
          qn = complement ? signal(complement.target).first : @ir.new_net
          @ir.add_sr_latch(s: expression(set).first, r: expression(reset).first,
                           en: expression(expr.condition).first, q: targets.first, qn: qn)
          true
        end

        def latch_controls(value, hold)
          case value
          when Ops::Mux
            return unless value.when_true.is_a?(Ops::Literal) && value.when_true.value.zero?

            set = value.when_false
            return unless set.is_a?(Ops::Mux) && hold.call(set.when_false)
            return unless set.when_true.is_a?(Ops::Literal) && set.when_true.value == 1

            [set.condition, value.condition]
          when Synthesis::AndInverter
            # firtool folds mux(r, 0, mux(s, 1, q)) to ~r & (s | q).
            # Both gates are commutative. Only accept positive feedback.
            return unless value.inputs.size == 2

            value.inputs.each_with_index do |set, i|
              next unless value.inverted[i].zero? && set.is_a?(Ops::BinaryOp) && set.op.to_sym == :|

              input = hold.call(set.left) ? set.right : (set.left if hold.call(set.right))
              next unless input

              reset = value.inputs[1 - i]
              if value.inverted[1 - i].zero?
                next unless reset.is_a?(Ops::UnaryOp) && reset.op.to_sym == :~

                reset = reset.operand
              end
              return [input, reset]
            end
            nil
          end
        end

        def lower_process(process, presets)
          state = next_state(process.statements)
          unless process.clocked
            state.each { |name, bits| connect(signal(name), bits) }
            return
          end

          clock = signal(process.clock).first if process.clock
          reset = signal(process.reset).first if process.reset
          reset = gate(:not, reset) if reset && process.reset_active_low
          state.each do |name, bits|
            reset_value = process.reset_values[name.to_sym] || process.reset_values[name]
            preset = presets[name.to_s]
            signal(name).each_with_index do |out, i|
              @ir.add_dff(d: bits[i], q: out, clock: clock, rst: reset_value.nil? ? nil : reset,
                          async_reset: process.reset_kind == :async && !reset.nil? && !reset_value.nil?,
                          reset_value: reset_value.to_i[i], initial_value: preset&.[](i))
            end
          end
        end

        # Evaluate nonblocking assignments against the old state. A missing
        # branch keeps the previous assignment or, by default, the register.
        def next_state(statements, previous = {})
          result = previous.dup
          statements.each do |stmt|
            case stmt
            when Ops::SeqAssign
              name = stmt.target.to_s
              result[name] = resize(expression(stmt.expr), signal(name).size)
            when Ops::If
              select = expression(stmt.condition).first
              yes = next_state(stmt.then_statements, result)
              no = next_state(stmt.else_statements, result)
              (yes.keys | no.keys).each do |name|
                result[name] = select_bits(select, yes.fetch(name) { signal(name) }, no.fetch(name) { signal(name) })
              end
            else
              raise ArgumentError, "Unsupported CIRCT statement #{stmt.class}"
            end
          end
          result
        end

        def allocate_memories(mod)
          # Unconnected child inputs are explicit constant assignments after
          # flattening. A tied-low write port leaves only the initial image.
          literals = mod.assigns.each_with_object({}) do |assign, map|
            map[assign.target.to_s] = assign.expr if assign.expr.is_a?(Ops::Literal)
          end
          constants = {}.compare_by_identity
          @writes = mod.write_ports.reject do |port|
            # firtool can move an initialized array's write enable into
            # per-word data muxes. A constant low clock still cannot write.
            next true if literals[port.clock.to_s]&.value&.zero?

            constant_write_bit(port.enable, literals, constants) == 0
          end.group_by { |port| port.memory.to_s }

          @memories = {}
          mod.memories.each do |memory|
            name = memory.name.to_s
            data = memory.initial_data || []
            @memories[name] = if @writes.key?(name)
                                Array.new(memory.depth) { Array.new(memory.width) { @ir.new_net } }
                              elsif data.all? { |word| word.to_i.zero? }
                                # Out-of-range reads also return zero.
                                [literal(0, memory.width)]
                              else
                                Array.new(memory.depth) { |i| literal(data[i].to_i, memory.width) }
                              end
          end
        end

        # Address guards and active-low enables can hide a tied-off child
        # input under several Synth ANDs. An unknown bit must retain storage
        # unless another input drives the AND low after edge inversion.
        def constant_write_bit(node, literals, constants)
          node = literals[node.name.to_s] if node.is_a?(Ops::Signal)
          return node.value[0] if node.is_a?(Ops::Literal)
          return unless node.is_a?(Synthesis::AndInverter)
          return constants[node] if constants.key?(node)

          result = 1
          node.inputs.each_with_index do |input, i|
            bit = constant_write_bit(input, literals, constants)
            if bit == node.inverted.fetch(i)
              result = 0
              break
            end
            result = nil if bit.nil?
          end
          constants[node] = result
        end

        # FIRRTL can lower an initialized RAM to one fixed update per word.
        # Decode only variable addresses, retaining source order for writes
        # that can select the same word on a given edge.
        def word_writes(memory, ports)
          words = Array.new(memory.depth) { [] }
          ports.each do |port|
            clock = signal(port.clock).first
            enable = expression(port.enable).first
            bits = resize(expression(port.data), memory.width)
            if port.addr.is_a?(Ops::Literal)
              words[literal_address(port.addr)]&.push([clock, enable, bits])
            else
              addr = expression(port.addr)
              words.each_with_index do |writes, index|
                writes << [clock, gate(:and, enable, match_integer(addr, index)), bits]
              end
            end
          end
          words
        end

        def literal_address(addr)
          addr.value & ((1 << addr.width) - 1)
        end

        def lower_memory_ports(mod)
          mod.memories.each do |memory|
            ports = @writes[memory.name.to_s]
            next unless ports

            controls = word_writes(memory, ports)
            @memories.fetch(memory.name.to_s).each_with_index do |outputs, address|
              writes = controls.fetch(address)
              value = memory.initial_data&.[](address).to_i
              if writes.empty?
                connect(outputs, literal(value, memory.width))
                next
              end
              clock, enable, data = writes.first
              outputs.each_with_index do |net, i|
                others = writes.drop(1).map { |clk, en, bits| { clock: clk, en: en, d: bits[i] } } if writes.size > 1
                @ir.add_dff(d: data[i], q: net, clock: clock, en: enable, reset_value: value[i], other_writes: others)
              end
            end
          end
          mod.sync_read_ports.each do |port|
            outputs = signal(port.data)
            inputs = resize(read_memory(port.memory, port.addr), outputs.size)
            enable = expression(port.enable).first if port.enable
            clock = signal(port.clock).first
            outputs.each_with_index { |out, i| @ir.add_dff(d: inputs[i], q: out, clock: clock, en: enable) }
          end
        end

        def read_memory(name, address)
          choices = @memories.fetch(name.to_s)
          empty = Array.new(choices.first.size, zero)
          return choices.fetch(literal_address(address), empty) if address.is_a?(Ops::Literal)

          expression(address).each do |bit|
            choices = choices.each_slice(2).map { |a, b| select_bits(bit, b || empty, a) }
          end
          choices.fetch(0)
        end

        def expression(expr, outputs: nil)
          @expressions[expr] ||= begin
            width = expr.width
            bits = case expr
                   when Synthesis::AndInverter
                     inputs = expr.inputs.zip(expr.inverted).map do |input, invert|
                       bits = expression(input)
                       if invert.zero?
                         bits
                       else
                         pins = outputs if expr.inputs.one?
                         bits.each_with_index.map { |net, i| gate(:not, net, output: pins&.[](i)) }
                       end
                     end
                     output_bits = outputs if inputs.size == 2
                     inputs.reduce do |a, b|
                       a.each_index.map { |i| gate(:and, a[i], b.fetch(i), output: output_bits&.[](i)) }
                     end
                   when Ops::Signal then signal(expr.name)
                   when Ops::Literal then literal(expr.value, width)
                   when Ops::UnaryOp then unary(expr, outputs)
                   when Ops::BinaryOp then binary(expr, outputs)
                   when Ops::Mux
                     select_bits(expression(expr.condition).first,
                                 resize(expression(expr.when_true), width),
                                 resize(expression(expr.when_false), width), outputs)
                   when Ops::Slice
                     last = expr.range.end - (expr.range.exclude_end? ? 1 : 0)
                     expression(expr.base).slice([expr.range.begin, last].min, width) || []
                   when Ops::Concat then expr.parts.reverse.flat_map { |part| expression(part) }
                   when Ops::Resize then expression(expr.expr)
                   when Ops::MemoryRead then read_memory(expr.memory, expr.addr)
                   else
                     raise ArgumentError, "Unsupported CIRCT expression #{expr.class}"
                   end
            resize(bits, width)
          end
        end

        # Only cell controls introduced while unpacking a memory survive
        # here. The Synth view rejects any other residual combinational op.
        def unary(expr, outputs)
          raise ArgumentError, "Unexpected cell control #{expr.op}" unless expr.op.to_sym == :~

          expression(expr.operand).each_with_index.map { |bit, i| gate(:not, bit, output: outputs&.[](i)) }
        end

        def binary(expr, outputs)
          a = expression(expr.left)
          # Unpacking a dynamic hw.array_get builds a mux tree after Synth.
          # Its only ordering tests are unsigned index < constant. From low
          # to high bits, a differing bit overrides the comparison so far.
          if expr.op.to_sym == :< && expr.right.is_a?(Ops::Literal)
            lower = a.each_with_index.reduce(zero) do |previous, (bit, i)|
              gate(expr.right.value[i].zero? ? :and : :or, gate(:not, bit), previous)
            end
            return [lower]
          end

          b = expression(expr.right)
          case expr.op.to_sym
          when :&, :|, :^
            cell = { :& => :and, :| => :or, :^ => :xor }.fetch(expr.op.to_sym)
            a.each_index.map { |i| gate(cell, a[i], b.fetch(i), output: outputs&.[](i)) }
          when :==
            [reduce(:and, a.each_index.map { |i| gate(:not, gate(:xor, a[i], b.fetch(i))) })]
          else
            raise ArgumentError, "Unexpected cell control #{expr.op}"
          end
        end
      end
    end
  end
end
