# frozen_string_literal: true

module RHDL
  module DSL
    module StateMachine
      def propagate
        fsm = self.class._state_machine
        return super unless fsm

        @_fsm_state ||= fsm.states[fsm.initial]&.value || 0
        @_prev_clk ||= 0
        @_delay_counters ||= {}

        clk_val = in_val(fsm.clock)
        rising = (@_prev_clk == 0 && clk_val == 1)
        @_prev_clk = clk_val

        # Handle reset
        if fsm.reset && in_val(fsm.reset) == 1
          @_fsm_state = fsm.states[fsm.initial]&.value || 0
          @_delay_counters = {}
        elsif rising
          # Find current state
          current_state_def = fsm.states.values.find { |s| s.value == @_fsm_state }

          if current_state_def
            # Evaluate transitions
            current_state_def.transitions.each do |trans|
              should_transition = false

              if trans.delay
                # Delay-based transition
                @_delay_counters[current_state_def.name] ||= 0
                @_delay_counters[current_state_def.name] += 1
                if @_delay_counters[current_state_def.name] >= trans.delay
                  should_transition = true
                  @_delay_counters[current_state_def.name] = 0
                end
              elsif trans.condition
                # Conditional transition
                if trans.condition.is_a?(Symbol)
                  should_transition = in_val(trans.condition) == 1
                elsif trans.condition.is_a?(Proc)
                  should_transition = instance_eval(&trans.condition)
                end
              else
                # Unconditional
                should_transition = true
              end

              if should_transition
                target_state = fsm.states[trans.target]
                @_fsm_state = target_state.value if target_state
                @_delay_counters.delete(current_state_def.name)
                break
              end
            end
          end
        end

        # Output current state value
        if fsm.state_output_name
          out_set(fsm.state_output_name, @_fsm_state)
        end

        # Set outputs based on current state
        current_state_def = fsm.states.values.find { |s| s.value == @_fsm_state }
        if current_state_def
          current_state_def.outputs.each do |output_name, value|
            out_set(output_name, value)
          end
        end
      end
    end
  end
end
