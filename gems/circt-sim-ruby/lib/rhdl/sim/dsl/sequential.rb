# frozen_string_literal: true

module RHDL
  module DSL
    module Sequential
      class SequentialContext
        def registers
          @registers ||= {}
        end

        def compute_custom_value(expr)
          return super unless expr.is_a?(BehaviorIfChain)

          mask_value(compute_value(expr.expression), expr.width)
        end
        private :compute_custom_value

        # Override to use SequentialEvaluator instead of BehaviorEvaluator
        # IMPORTANT: Uses non-blocking assignment semantics where all RHS values
        # are computed using OLD state values before any updates occur.
        def evaluate_for_simulation(input_values, &block)
          prepare_simulation(input_values, SequentialEvaluator, &block)

          # Non-blocking assignment semantics: compute ALL values first using
          # only input_values (old state), then store all results at once.
          # This prevents earlier assignments from affecting later ones.
          computed_values = {}
          @assignments.each do |assignment|
            target_name = assignment.target.name
            # compute_value will only see @input_values since @output_values is empty
            value = compute_value(assignment.expr)
            computed_values[target_name] = mask_value(value, assignment.target.width)
          end

          # Now store all computed values
          @output_values = computed_values
          @output_values
        end
      end

      module Registers
        # Define state initialization method
        def _init_seq_state
          return if @_seq_state
          @_derived_controls = self.class._sequential_blocks.any? do |seq_block|
            !@inputs.key?(seq_block.clock) || (seq_block.reset && !@inputs.key?(seq_block.reset))
          end
          @_clock_names = self.class._sequential_blocks.map(&:clock).compact.map(&:to_sym).uniq
          if respond_to?(:memory_clocks)
            @_clock_names |= memory_clocks
            @_decode_memory = !memory_clocks.empty? && self.class.behavior_defined?
          end
          parameters = parameter_values
          @_seq_resets = self.class._sequential_blocks.to_h do |seq_block|
            [seq_block, seq_block.resolved_reset_values(parameters)]
          end
          @_seq_state = @_seq_resets.values.reduce({}, :merge).merge(self.class._initial_values)
        end

        # Two-phase non-blocking assignment semantics (Verilog-style):
        # - sample_inputs: Called on ALL sequential components first, samples inputs
        # - update_outputs: Called on ALL sequential components after, updates outputs
        # This ensures all registers see the "old" values, not values updated by other registers

        # Override sample_inputs for two-phase propagation
        # Returns true if this is a rising edge (outputs will need updating)
        # Capture memory transactions and register inputs on the same edge.
        # The update phase publishes the results after every component samples.
        def sample_inputs
          _init_seq_state
          blocks = self.class._sequential_blocks
          return false if blocks.empty?

          rising_by_clock = sample_clock_edges(@_clock_names)
          memory_pending = respond_to?(:sample_memory_ports) && sample_memory_ports(rising_by_clock)
          @_pending_sequential_blocks = []

          blocks.each do |seq_block|
            needs_reset =
              if seq_block.reset
                reset_value = resolve_wire(seq_block.reset)&.get || 0
                if seq_block.reset_active_low
                  reset_value == 0
                else
                  reset_value == 1
                end
              else
                false
              end

            clock_name = seq_block.clock.to_sym
            rising = rising_by_clock.fetch(clock_name, false)
            next unless rising || (needs_reset && seq_block.reset_kind == :async)

            @_pending_sequential_blocks << {
              block: seq_block,
              reset: needs_reset
            }
          end

          # On any rising edge, ONLY sample input values. Next state will be
          # computed in update_outputs using these sampled values.
          if rising_by_clock.any?
            # Sample ALL input wire values NOW, before any register updates
            @_sampled_inputs = {}
            @inputs.each do |name, wire|
              @_sampled_inputs[name] = wire.get
            end
            # Combinational outputs can guard state updates (for example
            # FIFO empty/full). State values take precedence during evaluation.
            @outputs.each do |name, wire|
              @_sampled_inputs[name] = wire.get
            end
            # Also sample internal signals (wires from subcomponents, etc.)
            @internal_signals.each do |name, wire|
              @_sampled_inputs[name] = wire.get
            end
          else
            @_sampled_inputs = nil
          end

          memory_pending || @_pending_sequential_blocks.any?
        end

        # Helper to set state value on outputs OR internal signals
        def _set_state_value(name, value)
          if @outputs[name]
            @outputs[name].set(value)
          elsif @internal_signals[name]
            @internal_signals[name].set(value)
          end
        end

        # Override update_outputs for two-phase propagation
        # Called AFTER all sequential components have sampled inputs
        def update_outputs
          _init_seq_state

          pending_blocks = Array(@_pending_sequential_blocks)
          if pending_blocks.any?
            next_state_updates = {}
            pending_blocks.each do |entry|
              seq_block = entry.fetch(:block)
              block_updates =
                if entry[:reset]
                  @_seq_resets.fetch(seq_block)
                else
                  self.class.evaluate_sequential_blocks_with_inputs(
                    component: self,
                    input_values: @_sampled_inputs || {},
                    sequential_blocks: [seq_block]
                  )
                end

              block_updates.each do |name, value|
                next_state_updates[name.to_sym] = value
              end
            end

            next_state_updates.each do |name, value|
              @_seq_state[name.to_sym] = value
            end
          end

          commit_memory_ports if respond_to?(:commit_memory_ports)
          @_pending_sequential_blocks = []
          @_sampled_inputs = nil

          # Output state values (to both outputs and internal signals)
          @_seq_state.each do |name, value|
            _set_state_value(name, value)
          end

          # Process memory async reads (combinational, uses current values)
          settle_memory_outputs if respond_to?(:settle_memory_outputs)

          # Execute behavior block (combinational logic based on current state)
          self.class.execute_behavior_for_simulation(self) if self.class.respond_to?(:behavior_defined?) && self.class.behavior_defined?
        end

        def propagate
          _init_seq_state
          # The hierarchy samples its root along with every descendant.
          return propagate_subcomponents if @_decode_memory || (@local_dependency_graph && !@subcomponents.empty?)

          if @_derived_controls && self.class.behavior_defined?
            # Hierarchies settle combinational logic before sampling. Do the
            # same for standalone components with derived clocks or resets.
            self.class.execute_behavior_for_simulation(self)
          end

          # Single-phase: sample and update together
          sample_inputs
          update_outputs
        end

        # Define read_reg for accessing internal state
        def read_reg(name)
          _init_seq_state
          @_seq_state[name]
        end

        # Define write_reg for modifying internal state (for test setup)
        def write_reg(name, value)
          _init_seq_state
          @_seq_state[name] = value
          out_set(name, value)
        end
      end

      class_methods do
        # Execute sequential block for simulation
        def execute_sequential_for_simulation(component)
          return unless sequential_defined?

          # Gather input values from current wire values
          input_values = {}
          component.inputs.each do |name, wire|
            input_values[name] = wire.get
          end

          execute_sequential_with_inputs(component, input_values)
        end

        # Execute sequential block with pre-sampled input values
        # This is used for two-phase propagation where inputs were sampled earlier
        def execute_sequential_with_sampled_inputs(component, sampled_inputs)
          return unless sequential_defined?

          execute_sequential_with_inputs(component, sampled_inputs)
        end

        # Internal: execute sequential block with given input values
        def execute_sequential_with_inputs(component, input_values)
          return unless sequential_defined?

          outputs = evaluate_sequential_blocks_with_inputs(
            component: component,
            input_values: input_values,
            sequential_blocks: _sequential_blocks
          )

          outputs.each do |name, value|
            component.instance_variable_get(:@_seq_state)[name.to_sym] = value
          end
          outputs
        end

        def evaluate_sequential_blocks_with_inputs(component:, input_values:, sequential_blocks:)
          return {} if Array(sequential_blocks).empty?

          Array(sequential_blocks).each_with_object({}) do |sequential_block, merged_outputs|
            block_outputs = evaluate_single_sequential_block_with_inputs(
              component: component,
              input_values: input_values,
              sequential_block: sequential_block
            )
            block_outputs.each do |name, value|
              merged_outputs[name.to_sym] = value
            end
          end
        end

        def evaluate_single_sequential_block_with_inputs(component:, input_values:, sequential_block:)
          # Also include current state values (for register feedback)
          component._init_seq_state
          eval_inputs = input_values.each_with_object({}) { |(name, value), acc| acc[name.to_sym] = value }
          component.instance_variable_get(:@_seq_state).each do |name, value|
            eval_inputs[name.to_sym] = value
          end

          context = component.simulation_context_for(sequential_block) do
            SequentialContext.new(
              self,
              clock: sequential_block.clock,
              reset: sequential_block.reset,
              reset_kind: sequential_block.reset_kind,
              reset_active_low: sequential_block.reset_active_low,
              reset_values: sequential_block.resolved_reset_values(component.parameter_values),
              parameters: component.parameter_values
            )
          end
          # Set component reference for memory access in mem_read_expr
          context.component = component
          context.evaluate_for_simulation(eval_inputs, &sequential_block.block)
        end
      end
    end
  end
end
