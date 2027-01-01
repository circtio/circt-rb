# State Machine DSL for synthesizable sequential controllers
#
# This module provides DSL constructs for finite state machines that can be
# synthesized to Verilog.
#
# Example - Simple FSM:
#   class TrafficLight < RHDL::Sim::SequentialComponent
#     include RHDL::DSL::StateMachine
#
#     input :clk
#     input :rst
#     input :sensor
#     output :red
#     output :yellow
#     output :green
#     output :state, width: 2
#
#     state_machine clock: :clk, reset: :rst do
#       state :RED, value: 0 do
#         output red: 1, yellow: 0, green: 0
#         transition to: :GREEN, when_cond: :sensor
#       end
#
#       state :YELLOW, value: 1 do
#         output red: 0, yellow: 1, green: 0
#         transition to: :RED, after: 3
#       end
#
#       state :GREEN, value: 2 do
#         output red: 0, yellow: 0, green: 1
#         transition to: :YELLOW, when_cond: :sensor
#       end
#
#       initial_state :RED
#       output_state :state
#     end
#   end

require 'rhdl/support/concern'

module RHDL
  module DSL
    module StateMachine
      extend RHDL::Support::Concern

      # State definition
      class StateDef
        attr_reader :name, :value, :outputs, :transitions

        def initialize(name, value:)
          @name = name
          @value = value
          @outputs = {}       # { output_name => value }
          @transitions = []   # [ TransitionDef, ... ]
        end

        def output(**outputs)
          @outputs.merge!(outputs)
        end

        def transition(to:, when_cond: nil, after: nil)
          @transitions << TransitionDef.new(
            target: to,
            condition: when_cond,
            delay: after
          )
        end
      end

      # Transition definition
      class TransitionDef
        attr_reader :target, :condition, :delay

        def initialize(target:, condition: nil, delay: nil)
          @target = target
          @condition = condition
          @delay = delay
        end
      end

      # State machine builder
      class StateMachineBuilder
        attr_reader :clock, :reset, :states, :initial, :state_output_name, :state_width, :origin

        def initialize(clock:, reset: nil, origin: nil)
          @origin = origin
          @clock = clock
          @reset = reset
          @states = {}
          @initial = nil
          @state_output_name = nil
          @state_width = nil
        end

        def state(name, value:, &block)
          state_def = StateDef.new(name, value: value)
          state_def.instance_eval(&block) if block_given?
          @states[name] = state_def
        end

        def initial_state(name)
          @initial = name
        end

        def output_state(name, width: nil)
          @state_output_name = name
          @state_width = width if width
        end

        # Calculate required state width
        def calculated_state_width
          return @state_width if @state_width
          max_value = @states.values.map(&:value).max || 0
          [max_value.bit_length, 1].max
        end

        # Preserve the public inspection helper while sharing the compiler's
        # transition logic. The interpreter uses the declarations directly.
        def to_ir
          synthesis({}).description
        end

        def synthesis(widths)
          RHDL::DSL.require_compiler!
          require_relative 'codegen/state_machine'
          Synthesis.new(self, widths)
        end
      end

      class_methods do
        # Define a state machine
        #
        # @param clock [Symbol] Clock signal
        # @param reset [Symbol, nil] Optional reset signal
        # @yield [StateMachineBuilder] Block to configure the FSM
        #
        def state_machine(clock:, reset: nil, &block)
          origin = block.source_location if block.respond_to?(:source_location)
          @_state_machine = StateMachineBuilder.new(clock: clock, reset: reset, origin: origin)
          @_state_machine.instance_eval(&block)
        end

        def _state_machine
          @_state_machine
        end

        def state_machine_defined?
          !@_state_machine.nil?
        end
      end
    end
  end
end
