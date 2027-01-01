# frozen_string_literal: true

module RHDL
  module DSL
    module StateMachine
      # Lower the helper to the same clocked registers and expressions as
      # hand-written sequential blocks. All transitions see the previous state.
      class Synthesis
        IR = RHDL::Codegen::CIRCT::IR
        Error = RHDL::Codegen::CIRCT::FrontendError

        def initialize(fsm, widths)
          @fsm = fsm
          @widths = widths
          @states = fsm.states
          @initial = fsm.initial ? @states[fsm.initial] : @states.values.find { |s| s.value == 0 }
          raise Error, "Unknown initial state #{fsm.initial.inspect}" unless @initial
          codes = @states.values.map(&:value)
          unless codes.uniq.size == codes.size && codes.all? { |v| v.is_a?(Integer) && v >= 0 }
            raise Error, 'State values must be unique nonnegative integers'
          end
          width = fsm.calculated_state_width
          raise Error, 'State value does not fit output_state width' if codes.max.bit_length > width
          @state = IR::Signal.new(name: fresh(:_fsm_state), width: width)
          delays = @states.values.flat_map { |state| state.transitions.filter_map(&:delay) }
          unless delays.empty?
            unless delays.all? { |n| n.is_a?(Integer) && n.positive? }
              raise Error, 'State transition after: requires a positive cycle count'
            end
            @elapsed = IR::Signal.new(name: fresh(:_fsm_delay), width: delays.max.bit_length)
          end
          @next_state = {}
          @next_delay = {}
          @states.each_value { |state| transitions(state) }
        end

        def description
          names = @states.values.flat_map { |state| state.outputs.keys }.uniq
          outputs = names.to_h do |name|
            values = @states.transform_values do |s|
              literal(s.outputs.fetch(name, 0), @widths.fetch(name, 1))
            end
            [name, values]
          end
          { state_width: @state.width, initial_value: @initial.value, next_state: @next_state, outputs: outputs }
        end

        def append_to(regs, assigns, processes)
          [@fsm.clock, @fsm.reset].compact.each do |pin|
            raise Error, "Expected one-bit state machine control #{pin}" unless @widths[pin] == 1
          end
          @registers = regs
          @updates = []
          @resets = {}
          next_state = select(@state, @next_state, @state)
          register(@state, next_state, @initial.value)
          register(@elapsed, select(@state, @next_delay, zero_delay), 0) if @elapsed
          assign(assigns, @fsm.state_output_name, @state) if @fsm.state_output_name
          description.fetch(:outputs).each do |name, outputs|
            raise Error, "Unknown state machine output #{name}" unless @widths.key?(name)
            if @states.values.all? { |state| state.outputs.key?(name) }
              assign(assigns, name, select(@state, outputs, literal(0, @widths.fetch(name))))
            else
              # Omitted outputs keep their previous value, including across
              # an unrelated transition. Capture the value of the entered state.
              held = IR::Signal.new(name: name, width: @widths.fetch(name))
              active = outputs.select { |key, _| @states.fetch(key).outputs.key?(name) }
              register(held, select(next_state, active, held), @initial.outputs[name])
            end
          end
          processes << IR::Process.new(name: :state_machine, clocked: true, clock: @fsm.clock, reset: @fsm.reset,
                                       reset_values: @resets, reset_kind: :async, statements: @updates)
        end

        private

        def fresh(base)
          name = base
          i = 0
          name = :"#{base}_#{i += 1}" while @widths.key?(name)
          name
        end

        def assign(assigns, name, expr)
          assigns << IR::Assign.new(target: name, expr: expr, origin: @fsm.origin)
        end

        def register(signal, expr, initial)
          @registers << IR::Reg.new(name: signal.name, width: signal.width, initial_value: initial)
          @resets[signal.name] = initial if @fsm.reset && initial
          @updates << IR::SeqAssign.new(target: signal.name, expr: expr, origin: @fsm.origin)
        end

        def literal(value, width)
          IR::Literal.new(value: value, width: width)
        end

        def zero_delay
          @zero_delay ||= literal(0, @elapsed.width)
        end

        def select(state, by_name, default)
          cases = by_name.transform_keys { |key| [@states.fetch(key).value] }
          IR::Case.new(selector: state, cases: cases, default: default, width: default.width)
        end

        def choose(condition, yes, no)
          return yes unless condition

          IR::Mux.new(condition: condition, when_true: yes, when_false: no, width: yes.width)
        end

        def transitions(state)
          # The interpreter increments the shared counter each time it tests
          # a delayed transition, then clears it on any successful transition.
          attempts = 0
          branches = state.transitions.map do |t|
            target = @states[t.target] || raise(Error, "Unknown transition target #{t.target} in #{state.name}")
            if t.delay
              attempts += 1
              limit = [t.delay - attempts, 0].max
              condition = IR::BinaryOp.new(op: :>=, left: @elapsed, right: literal(limit, @elapsed.width), width: 1)
            elsif t.condition
              unless t.condition.is_a?(Symbol)
                raise Error, "when_cond requires a signal for synthesis. Ruby predicate in #{state.name}"
              end
              pin = IR::Signal.new(name: t.condition, width: @widths.fetch(t.condition, 1))
              condition = IR::BinaryOp.new(op: :==, left: pin, right: literal(1, pin.width), width: 1)
            end
            [condition, literal(target.value, @state.width)]
          end
          following = literal(state.value, @state.width)
          if @elapsed
            count = attempts.zero? ? zero_delay : IR::BinaryOp.new(
              op: :+, left: @elapsed, right: literal(attempts, @elapsed.width), width: @elapsed.width
            )
          end
          branches.reverse_each do |condition, target|
            following = choose(condition, target, following)
            count = choose(condition, zero_delay, count) if @elapsed
          end
          @next_state[state.name] = following
          @next_delay[state.name] = count if @elapsed
        end
      end
    end
  end
end
