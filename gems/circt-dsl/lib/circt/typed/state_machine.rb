# frozen_string_literal: true

module CIRCT
  module Typed
    class Definition
      attr_reader :callbacks

      # State machines are generators over ordinary registers and selects.
      # Only explicit Ruby predicates require an interpreter callback.
      def declare_machine(fsm)
        states = fsm.states
        initial = fsm.initial ? states[fsm.initial] : states.values.find { |s| s.value == 0 }
        raise Error, "Unknown initial state #{fsm.initial.inspect}" unless initial
        codes = states.values.map(&:value)
        unless codes.uniq.size == codes.size && codes.all? { |v| v.is_a?(Integer) && v >= 0 }
          raise Error, 'State values must be unique nonnegative integers'
        end
        width = fsm.calculated_state_width
        raise Error, 'State value does not fit output_state width' if codes.max.bit_length > width

        [fsm.clock, fsm.reset].compact.each do |pin|
          raise Error, "Expected one-bit state machine control #{pin}" unless self[pin].width == 1
        end
        clk = self[fsm.clock]
        clk = clk.as_clock unless clk.type.kind == :clock
        reset = self[fsm.reset].as_async_reset if fsm.reset
        state = machine_register(:_fsm_state, uint(width), clk, reset, initial.value)
        delays = states.values.flat_map { |s| s.transitions.filter_map(&:delay) }
        unless delays.empty?
          unless delays.all? { |n| n.is_a?(Integer) && n.positive? }
            raise Error, 'State transition after: requires a positive cycle count'
          end
          elapsed = machine_register(:_fsm_delay, uint(delays.max.bit_length), clk, reset, 0)
        end

        transitions, counts = {}, {}
        states.each_value do |source|
          transitions[source.value], counts[source.value] = machine_transitions(source, states, state, elapsed)
        end
        following = case_expr(state, transitions, default: state, width: width)
        connect(state, following)
        connect(elapsed, case_expr(state, counts, width: elapsed.width)) if elapsed
        connect(self[fsm.state_output_name], state) if fsm.state_output_name

        states.values.flat_map { |s| s.outputs.keys }.uniq.each do |name|
          output = self[name]
          active = states.values.filter_map { |s| [s.value, s.outputs[name]] if s.outputs.key?(name) }.to_h
          if active.size == states.size
            connect(output, case_expr(state, active, width: output.width))
          else
            # Omitted outputs retain their value when the machine enters
            # another state, so the register captures the next-state decode.
            held = machine_register(name, output.type, clk, reset, initial.outputs[name])
            connect(held, case_expr(following, active, default: held, width: output.width))
            connect(output, held)
          end
        end
      end

      private

      def machine_register(name, type, clock, reset, initial)
        options = {clock: clock, preset: initial}
        options.merge!(reset: reset, init: initial) if reset && !initial.nil?
        hardware_name = @names.key?(name) ? unique(name) : name
        @state_registers[name] = dont_touch(reg(hardware_name, type, **options))
      end

      def machine_transitions(source, states, state, elapsed)
        attempts = 0
        branches = source.transitions.map do |transition|
          at_source(transition.loc) do
            target = states.fetch(transition.target) do
              raise Error, "Unknown transition target #{transition.target} in #{source.name}"
            end
            if transition.delay
              # Multiple delayed choices share the cycle counter. Count one
              # attempt for each timeout examined, and clear it on success.
              attempts += 1
              condition = elapsed >= [transition.delay - attempts, 0].max
            elsif transition.condition.is_a?(Proc)
              message = "when_cond requires a signal for synthesis. Ruby predicate in #{source.name} at #{origin.join(':')}"
              condition = add(bool, op: :callback, message: message)
              @callbacks[condition.id] = transition.condition
            elsif transition.condition
              raise Error, "Expected when_cond signal in #{source.name}" unless transition.condition.is_a?(Symbol)
              condition = self[transition.condition] == 1
            end
            [condition, lit(target.value, width: state.width), transition.loc]
          end
        end
        following = lit(source.value, width: state.width)
        if elapsed
          zero = lit(0, width: elapsed.width)
          count = attempts.zero? ? zero : elapsed.add_wrap(attempts).resize(elapsed.width)
        end
        branches.reverse_each do |test, target, loc|
          at_source(loc) do
            following = test ? typed_mux(test, target, following) : target
            count = test ? typed_mux(test, zero, count) : zero if elapsed
          end
        end
        [following, count]
      end
    end
  end
end
