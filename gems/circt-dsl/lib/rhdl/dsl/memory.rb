# Memory DSL for synthesizable RAM/ROM components
#
# This module provides DSL constructs for memory arrays that can be synthesized
# to Verilog with proper BRAM inference.
#
# Example - Simple RAM with async read (distributed RAM):
#   class RAM256x8 < RHDL::Sim::Component
#     include RHDL::DSL::Memory
#
#     input :clk
#     input :we
#     input :addr, width: 8
#     input :din, width: 8
#     output :dout, width: 8
#
#     memory :mem, depth: 256, width: 8
#
#     sync_write :mem, clock: :clk, enable: :we, addr: :addr, data: :din
#     async_read :dout, from: :mem, addr: :addr
#   end
#
# Example - BRAM with sync read (for FPGA BRAM inference):
#   class BRAM256x8 < RHDL::Sim::Component
#     include RHDL::DSL::Memory
#
#     input :clk
#     input :we
#     input :addr, width: 8
#     input :din, width: 8
#     output :dout, width: 8
#
#     memory :mem, depth: 256, width: 8
#
#     sync_write :mem, clock: :clk, enable: :we, addr: :addr, data: :din
#     sync_read :dout, from: :mem, clock: :clk, addr: :addr
#   end
#
# Example - Expression-based enable (no intermediate wire needed):
#   class RAM < RHDL::Sim::Component
#     include RHDL::DSL::Memory
#
#     input :clk
#     input :cs, :we
#     input :addr, width: 8
#     input :din, width: 8
#     output :dout, width: 8
#
#     memory :mem, depth: 256, width: 8
#
#     # Enable can be an expression instead of a single signal
#     sync_write :mem, clock: :clk, enable: [:cs, :&, :we], addr: :addr, data: :din
#     async_read :dout, from: :mem, addr: :addr, enable: :cs
#   end
#
# Example - Multi-port memory (True Dual Port RAM):
#   class DualPortRAM < RHDL::Sim::Component
#     include RHDL::DSL::Memory
#
#     # Port A
#     input :clk_a, :cs_a, :we_a
#     input :addr_a, width: 8
#     input :din_a, width: 8
#     output :dout_a, width: 8
#
#     # Port B
#     input :clk_b, :cs_b
#     input :addr_b, width: 8
#     output :dout_b, width: 8
#
#     # Define memory with multiple ports using block syntax
#     memory :mem, depth: 256, width: 8 do |m|
#       m.write_port clock: :clk_a, enable: [:cs_a, :&, :we_a], addr: :addr_a, data: :din_a
#       m.sync_read_port clock: :clk_a, enable: :cs_a, addr: :addr_a, output: :dout_a
#       m.async_read_port enable: :cs_b, addr: :addr_b, output: :dout_b
#     end
#   end
#
# Example - Computed address in behavior blocks:
#   class Stack < RHDL::Sim::Component
#     include RHDL::DSL::Memory
#     include RHDL::DSL::Behavior
#
#     # ... ports and memory definition ...
#
#     behavior do
#       # Read with computed address (sp - 1)
#       dout <= mem_read_expr(:data, sp - lit(1, width: 5), width: 8)
#     end
#   end
#
# Example - Lookup Table (ROM):
#   class InstructionDecoder < RHDL::Sim::Component
#     include RHDL::DSL::Memory
#
#     input :opcode, width: 8
#     output :addr_mode, width: 4
#     output :alu_op, width: 4
#
#     lookup_table :decode do |t|
#       t.input :opcode, width: 8
#       t.output :addr_mode, width: 4
#       t.output :alu_op, width: 4
#
#       t.entry 0x00, addr_mode: 0, alu_op: 0   # BRK
#       t.entry 0x69, addr_mode: 1, alu_op: 0   # ADC imm
#       # ... or bulk define
#       t.add_entries({
#         0x00 => { addr_mode: 0, alu_op: 0 },
#         0x01 => { addr_mode: 1, alu_op: 1 },
#       })
#       t.default addr_mode: 0xF, alu_op: 0xF
#     end
#   end

require 'rhdl/support/concern'

module RHDL
  module DSL
    module Memory
      extend RHDL::Support::Concern

      # Memory definition for RAM/ROM
      class MemoryDef
        attr_reader :name, :depth, :width, :initial_values, :explicit_initial
        attr_reader :write_ports, :sync_read_ports, :async_read_ports

        def initialize(name, depth:, width:, initial_values: nil)
          @name = name
          @depth = depth
          @width = width
          @explicit_initial = !initial_values.nil? && !initial_values.empty?
          @initial_values = initial_values || Array.new(depth, 0)
          @write_ports = []
          @sync_read_ports = []
          @async_read_ports = []
        end

        def addr_width
          [(depth - 1).bit_length, 1].max
        end
      end

      # Builder for multi-port memory declarations
      class MemoryPortBuilder
        attr_reader :memory_def

        def initialize(memory_def)
          @memory_def = memory_def
        end

        # Add a write port to the memory
        # @param clock [Symbol] Clock signal
        # @param enable [Symbol, Array] Enable signal or expression (e.g., [:cs, :&, :we])
        # @param addr [Symbol] Address signal
        # @param data [Symbol] Data input signal
        def write_port(clock:, enable:, addr:, data:)
          @memory_def.write_ports << {
            clock: clock,
            enable: enable,
            addr: addr,
            data: data
          }
        end

        # Add a synchronous read port (registered output for BRAM)
        # @param clock [Symbol] Clock signal
        # @param addr [Symbol] Address signal
        # @param output [Symbol] Output signal
        # @param enable [Symbol, Array, nil] Optional enable signal or expression
        def sync_read_port(clock:, addr:, output:, enable: nil)
          @memory_def.sync_read_ports << {
            clock: clock,
            addr: addr,
            output: output,
            enable: enable
          }
        end

        # Add an asynchronous read port (combinational)
        # @param addr [Symbol] Address signal
        # @param output [Symbol] Output signal
        # @param enable [Symbol, Array, nil] Optional enable signal or expression
        def async_read_port(addr:, output:, enable: nil)
          @memory_def.async_read_ports << {
            addr: addr,
            output: output,
            enable: enable
          }
        end
      end

      # Enable expression - can be a symbol or an expression array
      # Expression format: [:signal1, :op, :signal2] where op is :& or :|
      # Nested expressions: [:signal1, :&, [:signal2, :|, :signal3]]
      class EnableExpr
        attr_reader :expr

        def initialize(expr)
          @expr = expr
        end

        # Check if this is a simple symbol or an expression
        def simple?
          @expr.is_a?(Symbol)
        end

        # Convert to IR expression for code generation
        # @param widths [Hash] Signal name => width mapping (optional)
        def to_ir(widths = {})
          expr_to_ir(@expr, widths)
        end

        private

        def expr_to_ir(e, widths)
          case e
          when Symbol
            width = widths.fetch(e, 1)
            signal = RHDL::Codegen::CIRCT::IR::Signal.new(name: e, width: width)
            # Each memory port samples bit zero, even for a wider input.
            return signal if width == 1

            RHDL::Codegen::CIRCT::IR::Slice.new(base: signal, range: 0..0, width: 1)
          when Integer
            RHDL::Codegen::CIRCT::IR::Literal.new(value: e & 1, width: 1)
          when Array
            if e.length == 3
              left = expr_to_ir(e[0], widths)
              op = e[1]
              right = expr_to_ir(e[2], widths)
              RHDL::Codegen::CIRCT::IR::BinaryOp.new(op: op, left: left, right: right, width: 1)
            else
              RHDL::Codegen::CIRCT::IR::Literal.new(value: 0, width: 1)
            end
          else
            RHDL::Codegen::CIRCT::IR::Literal.new(value: 1, width: 1)
          end
        end
      end

      # Synchronous write port definition
      class SyncWriteDef
        attr_reader :memory, :clock, :addr, :data

        def initialize(memory, clock:, enable:, addr:, data:)
          @memory = memory
          @clock = clock
          @enable_expr = EnableExpr.new(enable)
          @addr = addr
          @data = data
        end

        # Get enable (for backwards compatibility - returns symbol if simple, array if expression)
        def enable
          @enable_expr.expr
        end

        # Check if enable is an expression or simple symbol
        def enable_is_expression?
          !@enable_expr.simple?
        end

        # Convert enable to IR for code generation
        def enable_to_ir(widths = {})
          @enable_expr.to_ir(widths)
        end
      end

      # Asynchronous read definition
      class AsyncReadDef
        attr_reader :output, :memory, :addr

        def initialize(output, from:, addr:, enable: nil)
          @output = output
          @memory = from
          @addr = addr
          @enable_expr = enable ? EnableExpr.new(enable) : nil
        end

        def enable
          @enable_expr&.expr
        end

        def enable_is_expression?
          @enable_expr && !@enable_expr.simple?
        end

        # Convert enable to IR for code generation
        def enable_to_ir(widths = {})
          @enable_expr&.to_ir(widths)
        end
      end

      # Synchronous read definition (registered output for BRAM inference)
      class SyncReadDef
        attr_reader :output, :memory, :clock, :addr

        def initialize(output, from:, clock:, addr:, enable: nil)
          @output = output
          @memory = from
          @clock = clock
          @addr = addr
          @enable_expr = enable ? EnableExpr.new(enable) : nil
        end

        def enable
          @enable_expr&.expr
        end

        def enable_is_expression?
          @enable_expr && !@enable_expr.simple?
        end

        # Convert enable to IR for code generation
        def enable_to_ir(widths = {})
          @enable_expr&.to_ir(widths)
        end
      end

      # Lookup table builder
      class LookupTableBuilder
        attr_reader :name, :input_signal, :input_width, :outputs, :default_values
        attr_reader :entries, :origin

        def initialize(name, origin: nil)
          @origin = origin
          @name = name
          @input_signal = nil
          @input_width = 8
          @outputs = {}        # { name => width }
          @entries = {}        # { input_value => { output_name => value } }
          @default_values = {} # { output_name => value }
        end

        def input(name, width: 8)
          @input_signal = name
          @input_width = width
        end

        def output(name, width: 1)
          @outputs[name] = width
        end

        def entry(input_val, **output_vals)
          @entries[input_val] = output_vals
        end

        def add_entries(hash)
          @entries.merge!(hash)
        end

        def default(**output_vals)
          @default_values = output_vals
        end

        # Generate IR for synthesis
        def to_ir(widths: {})
          RHDL::DSL.require_compiler!
          @outputs.map do |output_name, output_width|
            output_width = widths.fetch(output_name, output_width)
            cases = @entries.transform_keys { |k| [k] }
                           .transform_values { |vals|
                             RHDL::Codegen::CIRCT::IR::Literal.new(
                               value: vals[output_name] || @default_values[output_name] || 0,
                               width: output_width
                             )
                           }

            default_ir = RHDL::Codegen::CIRCT::IR::Literal.new(
              value: @default_values[output_name] || 0,
              width: output_width
            )

            case_ir = RHDL::Codegen::CIRCT::IR::Case.new(
              selector: RHDL::Codegen::CIRCT::IR::Signal.new(name: @input_signal, width: widths.fetch(@input_signal, @input_width)),
              cases: cases,
              default: default_ir,
              width: output_width
            )

            RHDL::Codegen::CIRCT::IR::Assign.new(
              target: output_name,
              expr: case_ir, origin: @origin
            )
          end
        end
      end

      class_methods do
        # Define a memory array
        #
        # @param name [Symbol] Memory name
        # @param depth [Integer] Number of entries
        # @param width [Integer] Bits per entry
        # @param initial [Array, nil] Initial values
        # @yield [MemoryPortBuilder] Optional block for multi-port configuration
        #
        # @example Simple memory
        #   memory :ram, depth: 256, width: 8
        #
        # @example Multi-port memory with block
        #   memory :mem, depth: 256, width: 8 do |m|
        #     m.write_port clock: :clk_a, enable: :we_a, addr: :addr_a, data: :din_a
        #     m.sync_read_port clock: :clk_a, addr: :addr_a, output: :dout_a
        #     m.async_read_port addr: :addr_b, output: :dout_b
        #   end
        #
        def memory(name, depth:, width:, initial: nil, readonly: false, &block)
          @_memories ||= {}
          mem_def = MemoryDef.new(name, depth: depth, width: width, initial_values: initial)
          @_memories[name] = mem_def

          # If a block is provided, use it to configure ports
          if block_given?
            builder = MemoryPortBuilder.new(mem_def)
            block.call(builder)

            # Register ports from builder
            mem_def.write_ports.each do |wp|
              sync_write(name, clock: wp[:clock], enable: wp[:enable], addr: wp[:addr], data: wp[:data])
            end

            mem_def.sync_read_ports.each do |rp|
              sync_read(rp[:output], from: name, clock: rp[:clock], addr: rp[:addr], enable: rp[:enable])
            end

            mem_def.async_read_ports.each do |rp|
              async_read(rp[:output], from: name, addr: rp[:addr], enable: rp[:enable])
            end
          end
        end

        def _memories
          @_memories || {}
        end

        # Define a synchronous write port
        #
        # @param memory [Symbol] Memory to write to
        # @param clock [Symbol] Clock signal
        # @param enable [Symbol] Write enable signal
        # @param addr [Symbol] Address signal
        # @param data [Symbol] Data input signal
        #
        # @example
        #   sync_write :mem, clock: :clk, enable: :we, addr: :addr, data: :din
        #
        def sync_write(memory, clock:, enable:, addr:, data:)
          @_sync_writes ||= []
          @_sync_writes << SyncWriteDef.new(memory, clock: clock, enable: enable, addr: addr, data: data)
        end

        def _sync_writes
          @_sync_writes || []
        end

        # Define an asynchronous read
        #
        # @param output [Symbol] Output signal name
        # @param from [Symbol] Memory to read from
        # @param addr [Symbol] Address signal
        # @param enable [Symbol, nil] Optional enable signal
        #
        # @example
        #   async_read :dout, from: :mem, addr: :addr
        #
        def async_read(output, from:, addr:, enable: nil)
          @_async_reads ||= []
          @_async_reads << AsyncReadDef.new(output, from: from, addr: addr, enable: enable)
        end

        def _async_reads
          @_async_reads || []
        end

        # Define a synchronous read (registered output for BRAM inference)
        #
        # @param output [Symbol] Output signal name
        # @param from [Symbol] Memory to read from
        # @param clock [Symbol] Clock signal
        # @param addr [Symbol] Address signal
        # @param enable [Symbol, nil] Optional enable signal
        #
        # @example
        #   sync_read :dout, from: :mem, clock: :clk, addr: :addr
        #
        # This generates proper BRAM read inferencing in synthesis:
        #   always @(posedge clk) begin
        #     dout <= mem[addr];
        #   end
        #
        def sync_read(output, from:, clock:, addr:, enable: nil)
          @_sync_reads ||= []
          @_sync_reads << SyncReadDef.new(output, from: from, clock: clock, addr: addr, enable: enable)
        end

        def _sync_reads
          @_sync_reads || []
        end

        # Define a lookup table (combinational ROM)
        #
        # @param name [Symbol] Lookup table name
        # @yield [LookupTableBuilder] Block to configure the table
        #
        # @example
        #   lookup_table :decode do |t|
        #     t.input :opcode, width: 8
        #     t.output :addr_mode, width: 4
        #     t.entry 0x00, addr_mode: 0
        #     t.default addr_mode: 0xF
        #   end
        #
        def lookup_table(name, &block)
          @_lookup_tables ||= {}
          origin = block.source_location if block.respond_to?(:source_location)
          builder = LookupTableBuilder.new(name, origin: origin)
          block.call(builder)
          @_lookup_tables[name] = builder
        end

        def _lookup_tables
          @_lookup_tables || {}
        end

        # Check if memory DSL features are defined
        def memory_dsl_defined?
          !_memories.empty? || !_lookup_tables.empty?
        end
      end

      # Keep the initializer on the declaring class so a custom initializer
      # can own storage and suppress the default memory-port scheduling.
      included do
        def initialize(name = nil, **kwargs)
          super
          initialize_memories
        end
      end
    end
  end
end
