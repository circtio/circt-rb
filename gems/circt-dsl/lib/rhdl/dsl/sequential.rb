# Sequential Behavior DSL for synthesis
#
# This module extends the behavior DSL to support sequential logic patterns
# that can be synthesized to Verilog with proper clock domain handling.
#
# Example - D Flip-Flop:
#   class DFF < SequentialComponent
#     input :clk
#     input :rst
#     input :d
#     output :q
#
#     sequential clock: :clk, reset: :rst do
#       q <= d
#     end
#   end
#
# Example - Counter with case:
#   class Counter < SequentialComponent
#     input :clk
#     input :rst
#     input :mode, width: 2
#     output :count, width: 8
#
#     sequential clock: :clk, reset: :rst, reset_values: { count: 0 } do
#       count <= case_of(mode,
#         0 => count,           # Hold
#         1 => count + 1,       # Count up
#         2 => count - 1,       # Count down
#         default: 0            # Reset
#       )
#     end
#   end
#
# Example - ALU with case:
#   class ALU < SequentialComponent
#     input :clk
#     input :a, width: 8
#     input :b, width: 8
#     input :op, width: 4
#     output :result, width: 8
#
#     sequential clock: :clk do
#       result <= case_of(op,
#         0x00 => a + b,
#         0x01 => a - b,
#         0x02 => a & b,
#         0x03 => a | b,
#         0x04 => a ^ b,
#         0x05 => a << 1,
#         0x06 => a >> 1,
#         default: a
#       )
#     end
#   end

require 'rhdl/support/concern'

module RHDL
  module DSL
    module Sequential
      extend RHDL::Support::Concern

      class << self
        def active_low_reset_name?(name)
          reset_name = name.to_s
          reset_name == 'rstn' || reset_name == 'resetn' ||
            reset_name.end_with?('_n', '_l', '_rstn', '_resetn')
        end
      end

      # Share case evaluation and cache-aware lowering with combinational logic.
      class BehaviorCase < Behavior::BehaviorCaseSelect
        alias default_case default_val

        def self.result_width(cases)
          first = cases.values.first
          first.is_a?(Behavior::BehaviorExpr) ? first.width : 8
        end

        def initialize(selector, cases, default_case: nil, width: 8)
          choices = {}
          cases.each do |keys, value|
            Array(keys).each { |key| choices[key] = value }
          end
          super(selector, choices, default_val: default_case, width: width)
        end
      end

      # If-elsif-else chain for synthesis
      class BehaviorIfChain < Behavior::BehaviorExpr
        attr_reader :conditions, :branches, :else_branch

        def initialize(width: 8)
          @conditions = []
          @branches = []
          @else_branch = nil
          super(width: width)
        end

        def when_cond(condition, value)
          @expression = nil
          cond = condition.is_a?(Behavior::BehaviorExpr) ? condition : Behavior::BehaviorLiteral.new(condition)
          val = value.is_a?(Behavior::BehaviorExpr) ? value : Behavior::BehaviorLiteral.new(value, width: @width)
          @conditions << cond
          @branches << val
          self
        end

        def else_val(value)
          @expression = nil
          @else_branch = value.is_a?(Behavior::BehaviorExpr) ? value : Behavior::BehaviorLiteral.new(value, width: @width)
          self
        end

        # The first matching condition wins in simulation and synthesis.
        def expression
          @expression ||= begin
            result = @else_branch || Behavior::BehaviorLiteral.new(0, width: @width)
            (@conditions.length - 1).downto(0) do |i|
              result = Behavior::BehaviorConditional.new(
                @conditions[i], when_true: @branches[i], when_false: result, width: @width
              )
            end
            result
          end
        end

        def to_ir(cache = nil)
          expression.to_ir(cache)
        end
      end

      # Sequential block definition
      class SequentialBlock
        attr_reader :clock, :reset, :reset_kind, :reset_active_low, :reset_values, :block

        def initialize(clock:, reset: nil, reset_kind: :async, reset_values: {}, reset_active_low: nil, &block)
          raise ArgumentError, 'reset_kind must be :async or :sync' unless %i[async sync].include?(reset_kind)

          @clock = clock
          @reset = reset
          @reset_kind = reset_kind
          # mruby cannot reference a previous keyword in a default argument.
          @reset_active_low = reset_active_low.nil? ? Sequential.active_low_reset_name?(reset) : reset_active_low
          @reset_values = reset_values
          @block = block
        end

        # A symbolic reset value binds to a parameter of this instance.
        def resolved_reset_values(parameters)
          @reset_values.each_with_object({}) do |(name, value), resolved|
            resolved[name.to_sym] = value.is_a?(Symbol) ? parameters.fetch(value) : value
          end
        end
      end

      # These internal values are also loaded by the browser's minimal mruby
      # runtime, which has positional Struct constructors.
      SequentialAssign = Struct.new(:target, :expr, :origin)
      SequentialIR = Struct.new(:clock, :reset, :reset_values, :assignments, :reset_active_low, :reset_kind)

      # All clocked blocks share one set of signal names and resolved widths
      # per elaboration. Each block gets its own assignment context and locals.
      class SynthesisSignals
        attr_reader :readers

        def initialize(component, parameters)
          @definitions = {}
          Behavior::BehaviorContext.each_signal(component, parameters) do |name, width, writable|
            @definitions[name] = [width, writable]
          end

          @readers = Module.new
          @definitions.each_key { |name| @readers.define_method(name) { @proxies[name] } }
        end

        def bind(context)
          BlockProxies.new(@definitions, context)
        end

        class BlockProxies
          def initialize(definitions, context)
            @definitions = definitions
            @context = context
            @bound = {}
          end

          def key?(name)
            @definitions.key?(name)
          end

          def [](name)
            @bound[name] ||= begin
              width, writable = @definitions.fetch(name) { return nil }
              @context.build_proxy(name, width, writable)
            end
          end
        end
      end

      # Context for sequential evaluation
      class SequentialContext < Behavior::BehaviorContext
        def initialize(component_class, clock:, reset: nil, reset_kind: :async, reset_values: {}, parameters: {},
                       reset_active_low: nil)
          super(component_class, parameters: parameters)
          @clock = clock
          @reset = reset
          @reset_kind = reset_kind
          @reset_active_low = reset_active_low.nil? ? Sequential.active_low_reset_name?(reset) : reset_active_low
          @reset_values = reset_values
        end

        # For synthesis: generate always @(posedge clk) block IR
        def to_sequential_ir(signals: nil, &block)
          RHDL::DSL.require_compiler!
          synthesis_mode!
          if signals
            @proxies = signals.bind(self)
            evaluator = SequentialEvaluator.new(self, @proxies, readers: signals.readers)
          else
            evaluator = SequentialEvaluator.new(self, create_proxies)
          end
          evaluator.evaluate(&block)
          ir_cache = {}

          assignments = @assignments.map do |a|
            SequentialAssign.new(a.target.name, a.expr.to_ir(ir_cache), a.origin)
          end
          SequentialIR.new(@clock, @reset, @reset_values, assignments, @reset_active_low, @reset_kind)
        end
      end

      # Evaluator with case_of support
      class SequentialEvaluator < Behavior::BehaviorEvaluator
        def evaluate(&block)
          super(clocked: true, &block)
        end

        # Clocked mux and if_else use the true arm's width. Changing it
        # would move adjacent bits in a concatenation before register writeback.
        def mux(condition, when_true, when_false)
          high = when_true.is_a?(Behavior::BehaviorExpr) ? when_true : Behavior::BehaviorLiteral.new(when_true)
          low = when_false.is_a?(Behavior::BehaviorExpr) ? when_false : Behavior::BehaviorLiteral.new(when_false)
          Behavior::BehaviorConditional.new(condition, when_true: high, when_false: low, width: high.width)
        end

        # Both clocked case helpers use the first choice, or eight bits
        # when the choice is a plain integer. case_expr keeps its explicit width.
        def case_select(selector, cases, default: 0)
          Behavior::BehaviorCaseSelect.new(selector, cases, default_val: default, width: BehaviorCase.result_width(cases))
        end

        # Case expression helper
        # @example
        #   result <= case_of(op,
        #     0 => a + b,
        #     1 => a - b,
        #     default: a
        #   )
        def case_of(selector, cases_hash)
          default_val = cases_hash[:default]
          cases_hash = cases_hash.except(:default)

          BehaviorCase.new(selector, cases_hash, default_case: default_val, width: BehaviorCase.result_width(cases_hash))
        end

        # If-chain helper for complex conditionals
        # @example
        #   result <= if_chain(width: 8)
        #     .when_cond(a == 0, lit(0, width: 8))
        #     .when_cond(a < 10, a + 1)
        #     .else_val(a - 1)
        def if_chain(width: 8)
          BehaviorIfChain.new(width: width)
        end

        # Local variable for intermediate computation
        # In synthesis, these become wires
        # @param name [Symbol] The local variable name
        # @param expr [BehaviorExpr, Integer] The expression to assign
        # @param width [Integer] Optional width override
        def local(name, expr, width: nil)
          wrapped = if expr.is_a?(Behavior::BehaviorExpr)
            expr
          else
            Behavior::BehaviorLiteral.new(expr, width: width || 8)
          end
          wrapped = Behavior::BehaviorResize.new(wrapped, width: width) if width && wrapped.width != width
          # Store as a signal proxy for later reference
          @local_vars ||= {}
          @local_vars[name] = wrapped
          define_singleton_method(name) { @local_vars[name] }
          wrapped
        end
      end

      # Only classes declaring clocked blocks participate in register updates.
      # The optional Ruby simulator supplies this mixin's implementation.
      module Registers
      end

      class_methods do
        # Define a sequential (clocked) behavior block
        #
        # @param clock [Symbol] The clock signal name
        # @param reset [Symbol, nil] Optional reset signal
        # @param reset_kind [Symbol] :async (default) or :sync to sample reset only on the rising edge
        # @param reset_active_low [Boolean] Override reset polarity inferred from the signal name
        # @param reset_values [Hash] Values to set on reset
        # @param initial_values [Hash] Explicit power-on values, independent of the reset input
        #
        # @example Simple register
        #   sequential clock: :clk do
        #     q <= d
        #   end
        #
        # @example With async reset
        #   sequential clock: :clk, reset: :rst, reset_values: { q: 0 } do
        #     q <= d
        #   end
        #
        def sequential(clock:, reset: nil, reset_kind: :async, reset_values: {}, initial_values: {},
                       reset_active_low: nil, &block)
          @_sequential_blocks ||= []
          @_sequential_blocks << SequentialBlock.new(
            clock: clock,
            reset: reset,
            reset_kind: reset_kind,
            reset_active_low: reset_active_low,
            reset_values: reset_values,
            &block
          )

          # Store reset values at class level for state initialization
          @_reset_values = _reset_values.merge(
            reset_values.each_with_object({}) { |(name, value), acc| acc[name.to_sym] = value }
          )

          @_initial_values = _initial_values.merge(initial_values.transform_keys(&:to_sym))
          include Registers
        end

        def _initial_values
          @_initial_values || {}
        end

        def _reset_values
          @_reset_values || {}
        end

        def _sequential_blocks
          @_sequential_blocks || []
        end

        def _sequential_block
          _sequential_blocks.last
        end

        def sequential_defined?
          _sequential_blocks.any?
        end

        # Execute sequential block for synthesis - returns IR
        def execute_sequential_for_synthesis(parameters: {})
          return nil unless sequential_defined?

          parameters = resolve_codegen_parameters(parameters) if parameters.empty? && !_parameter_defs.empty?
          blocks = _sequential_blocks
          signals = SynthesisSignals.new(self, parameters) if blocks.length > 1
          blocks.map do |sequential_block|
            context = SequentialContext.new(
              self,
              clock: sequential_block.clock,
              reset: sequential_block.reset,
              reset_kind: sequential_block.reset_kind,
              reset_active_low: sequential_block.reset_active_low,
              reset_values: sequential_block.resolved_reset_values(parameters),
              parameters: parameters
            )
            context.to_sequential_ir(signals: signals, &sequential_block.block)
          end
        end
      end
    end
  end
end
