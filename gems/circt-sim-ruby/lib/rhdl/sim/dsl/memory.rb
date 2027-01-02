# frozen_string_literal: true

module RHDL
  module DSL
    module Memory
      class EnableExpr
        # Evaluate the expression given a signal value lookup proc
        def evaluate(signal_lookup)
          if simple?
            signal_lookup.call(@expr)
          else
            eval_expr(@expr, signal_lookup)
          end
        end

        private

        def eval_expr(e, signal_lookup)
          return signal_lookup.call(e) if e.is_a?(Symbol)
          return e if e.is_a?(Integer)

          if e.is_a?(Array) && e.length == 3
            left = eval_expr(e[0], signal_lookup)
            op = e[1]
            right = eval_expr(e[2], signal_lookup)

            case op
            when :& then left & right
            when :| then left | right
            when :^ then left ^ right
            else left & right
            end
          else
            0
          end
        end
      end

      class SyncWriteDef
        # Evaluate enable given a signal lookup proc
        def evaluate_enable(signal_lookup)
          @enable_expr.evaluate(signal_lookup)
        end
      end

      class AsyncReadDef
        def evaluate_enable(signal_lookup)
          return 1 if @enable_expr.nil?
          @enable_expr.evaluate(signal_lookup)
        end
      end

      class SyncReadDef
        def evaluate_enable(signal_lookup)
          return 1 if @enable_expr.nil?
          @enable_expr.evaluate(signal_lookup)
        end
      end

      NO_MEMORY_CLOCKS = [].freeze

      def memory_clocks
        # Some components declare synthesis ports but use a custom Ruby
        # model for storage and propagation. Only schedule DSL-owned RAM.
        @_memory_clocks || NO_MEMORY_CLOCKS
      end

      # Memory-only components sample and commit in the same two phases as
      # registers. If the memory mixin was included after a sequential
      # declaration, let the register scheduler sample their shared edges.
      def sample_inputs
        return super if is_a?(Sequential::Registers)

        sample_memory_ports(sample_clock_edges(memory_clocks))
      end

      def update_outputs
        return super if is_a?(Sequential::Registers)

        commit_memory_ports
      end

      # Capture read values, write addresses and data before the first
      # update. A synchronous read on a write edge sees the previous byte,
      # as with the clocked load generated in MLIR.
      def sample_memory_ports(rising)
        return false if rising.empty?

        lookup = ->(name) { signal_val(name) }
        @_memory_reads = self.class._sync_reads.filter_map do |port|
          next unless rising[port.clock] && (port.evaluate_enable(lookup) & 1) == 1

          [port.output, mem_read(port.memory, signal_val(port.addr))]
        end
        @_memory_writes = self.class._sync_writes.filter_map do |port|
          next unless rising[port.clock] && (port.evaluate_enable(lookup) & 1) == 1

          [port.memory, signal_val(port.addr), signal_val(port.data), self.class._memories[port.memory].width]
        end
        @_memory_reads.any? || @_memory_writes.any?
      end

      def commit_memory_ports
        @_memory_reads&.each { |output, value| out_set(output, value) }
        @_memory_writes&.each { |memory, addr, data, width| mem_write(memory, addr, data, width) }
        @_memory_reads = @_memory_writes = nil
      end

      def settle_memory_outputs
        process_memory_async_reads unless self.class._async_reads.empty?
        process_memory_lookup_tables unless self.class._lookup_tables.empty?
      end

      # Decode addresses and enables before sampling. Settle asynchronous
      # outputs again after all registers and memory ports have committed.
      def propagate
        return super if is_a?(Sequential::Registers)

        return propagate_subcomponents if (@local_dependency_graph && !@subcomponents.empty?) ||
                                          self.class.behavior_defined?

        update_outputs if !memory_clocks.empty? && sample_inputs
        settle_memory_outputs
      end

      # Initialize memory arrays and load contents if provided
      def initialize_memories
        @_memory_clocks = (self.class._sync_writes + self.class._sync_reads).map(&:clock).uniq.freeze
        @_memory_arrays = {}
        self.class._memories.each do |name, mem_def|
          @_memory_arrays[name] = mem_def.initial_values.dup
        end

        # Load contents if @contents parameter is set (from parameter DSL)
        load_initial_contents if instance_variable_defined?(:@contents) && !@contents.empty?
      end

      # Load initial contents into the first memory (convention for ROM/RAM)
      def load_initial_contents
        return unless @_memory_arrays && !@_memory_arrays.empty?

        # Find the first memory and its width
        mem_name, _mem_array = @_memory_arrays.first
        mem_def = self.class._memories[mem_name]
        width = mem_def&.width || 8
        depth = mem_def&.depth || 256

        @contents.each_with_index do |v, i|
          break if i >= depth
          mem_write(mem_name, i, v, width)
        end
      end

      # Memory read for simulation
      def mem_read(memory, addr)
        return 0 unless addr.between?(0, self.class._memories.fetch(memory).depth - 1)

        @_memory_arrays[memory][addr] || 0
      end

      # Memory write for simulation
      def mem_write(memory, addr, data, width)
        return unless addr.between?(0, self.class._memories.fetch(memory).depth - 1)

        mask = (1 << width) - 1
        @_memory_arrays[memory][addr] = data & mask
      end

      # Get signal value from inputs, outputs, internal signals, or sequential state
      # This allows Memory to work with register-based addresses
      def signal_val(name)
        # Try input first
        if @inputs && @inputs[name]
          return @inputs[name].get
        end
        # Try sequential state (for registers managed by Sequential DSL)
        if @_seq_state && @_seq_state.key?(name)
          return @_seq_state[name]
        end
        # Try internal signals
        if @internal_signals && @internal_signals[name]
          return @internal_signals[name].get
        end
        # Try output
        if @outputs && @outputs[name]
          return @outputs[name].get
        end
        0
      end

      # Process async reads - uses current values (combinational)
      def process_memory_async_reads
        signal_lookup = ->(name) { signal_val(name) }

        self.class._async_reads.each do |read_def|
          enable_val = read_def.evaluate_enable(signal_lookup)
          if (enable_val & 1) == 1
            addr = signal_val(read_def.addr)
            value = mem_read(read_def.memory, addr)
            out_set(read_def.output, value)
          else
            out_set(read_def.output, 0)
          end
        end
      end

      # Process lookup tables
      def process_memory_lookup_tables
        self.class._lookup_tables.each do |_name, table|
          input_val = signal_val(table.input_signal)

          table.outputs.each do |output_name, _width|
            value = if table.entries.key?(input_val)
                     table.entries[input_val][output_name] || table.default_values[output_name] || 0
                   else
                     table.default_values[output_name] || 0
                   end
            out_set(output_name, value)
          end
        end
      end
    end
  end
end
