# frozen_string_literal: true

module RHDL
  module DSL
    module Behavior
      SIM_MODE = :simulation

      class BehaviorContext
        attr_reader :input_values, :output_values
        attr_accessor :component

        def simulation_mode!
          @prepared_block = nil
          @mode = SIM_MODE
          @assignments.clear
          @locals.clear
          self
        end

        def simulation?
          @mode == SIM_MODE
        end

        def prepare_simulation(input_values, evaluator, &block)
          @input_values = input_values.transform_keys(&:to_sym)
          @output_values = {}
          return if simulation? && @prepared_block.equal?(block)

          simulation_mode!
          evaluator.new(self, create_proxies).evaluate(&block)
          @prepared_block = block if @component&.instance_variable_defined?(:@simulation_contexts)
        end

        # Evaluate for simulation - returns hash of output values
        def evaluate_for_simulation(input_values, &block)
          prepare_simulation(input_values, BehaviorEvaluator, &block)

          # Process assignments and compute output values
          @assignments.each do |assignment|
            target_name = assignment.target.name
            value = compute_value(assignment.expr)
            @output_values[target_name] = mask_value(value, assignment.target.width)
          end

          @output_values
        end

        private

        # Compute the actual value of an expression during simulation
        def compute_value(expr)
          case expr
          when BehaviorLiteral
            mask_value(expr.value, expr.width)
          when BehaviorLocal
            # Evaluate the underlying expression
            mask_value(compute_value(expr.expr), expr.width)
          when BehaviorResize
            mask_value(compute_value(expr.expr), expr.width)
          when BehaviorBranchValue
            compute_branch(expr)
          when BehaviorSignalRef
            # Check output_values first so that values computed earlier in this
            # behavior block execution are visible to later assignments
            mask_value(@output_values[expr.name] || @input_values[expr.name] || 0, expr.width)
          when BehaviorBinaryOp
            compute_binary(expr.op, compute_value(expr.left), compute_value(expr.right), expr.width, expr.left.width)
          when BehaviorUnaryOp
            compute_unary(expr.op, compute_value(expr.operand), expr.width, expr.operand.width)
          when BehaviorBitSelect
            # Handle dynamic index (expr.index can be an expression or integer)
            idx = expr.index.is_a?(Integer) ? expr.index : compute_value(expr.index)
            (compute_value(expr.base) >> idx) & 1
          when BehaviorSlice
            base_val = compute_value(expr.base)
            mask = (1 << expr.width) - 1
            low = [expr.range.begin, expr.range.end].min
            (base_val >> low) & mask
          when BehaviorConcat
            result = 0
            offset = 0
            expr.parts.reverse.each do |part|
              result |= (mask_value(compute_value(part), part.width) << offset)
              offset += part.width
            end
            mask_value(result, expr.width)
          when BehaviorReplicate
            base_val = mask_value(compute_value(expr.expr), expr.expr.width)
            result = 0
            offset = 0
            expr.times.times do
              result |= (base_val << offset)
              offset += expr.expr.width
            end
            mask_value(result, expr.width)
          when BehaviorConditional
            cond_val = compute_value(expr.condition)
            if cond_val != 0
              mask_value(compute_value(expr.when_true_expr), expr.width)
            else
              mask_value(expr.when_false_expr ? compute_value(expr.when_false_expr) : 0, expr.width)
            end
          when BehaviorCaseSelect
            selector_val = compute_value(expr.selector)
            branch = expr.cases.fetch(selector_val, expr.default_val)
            mask_value(compute_value(branch), expr.width)
          when BehaviorMemoryRead
            # For simulation, need component reference with memory arrays
            if @component && @component.respond_to?(:mem_read)
              addr_val = compute_value(expr.addr)
              mask_value(@component.mem_read(expr.memory_name, addr_val), expr.width)
            else
              0  # No component reference or mem_read not available
            end
          when Integer
            expr
          else
            compute_custom_value(expr)
          end
        end

        def compute_custom_value(expr)
          raise "Unknown expression type: #{expr.class}"
        end

        def compute_branch(expr)
          outer = @output_values
          @output_values = outer.dup
          expr.assignments.each do |write|
            @output_values[write[:target]] = mask_value(compute_value(write[:expr]), write[:width])
          end
          @output_values.fetch(expr.name)
        ensure
          @output_values = outer
        end

        def compute_binary(op, left, right, width, operand_width = width)
          mask = (1 << width) - 1
          result = case op
          when *Signed::OPS then Signed.evaluate(op, left, right, operand_width) || 0
          when :& then left & right
          when :| then left | right
          when :^ then left ^ right
          when :+ then left + right
          when :- then left - right
          when :* then left * right
          when :/ then right != 0 ? left / right : 0
          when :% then right != 0 ? left % right : 0
          when :<< then left << right
          when :>> then left >> right
          when :== then (left == right) ? 1 : 0
          when :!= then (left != right) ? 1 : 0
          when :< then (left < right) ? 1 : 0
          when :> then (left > right) ? 1 : 0
          when :<= then (left <= right) ? 1 : 0
          when :>= then (left >= right) ? 1 : 0
          else
            raise "Unknown binary operator: #{op}"
          end
          result & mask
        end

        def compute_unary(op, operand, width, operand_width)
          mask = (1 << width) - 1
          case op
          when :~ then (~operand) & mask
          when :- then (-operand) & mask
          when :reduce_and then operand == (1 << operand_width) - 1 ? 1 : 0
          when :reduce_or then operand.zero? ? 0 : 1
          when :reduce_xor then operand.to_s(2).count('1') & 1
          else
            raise "Unknown unary operator: #{op}"
          end
        end

        def mask_value(value, width)
          value & ((1 << width) - 1)
        end
      end

      class_methods do
        # Execute behavior block for simulation
        def execute_behavior_for_simulation(component)
          return unless @_behavior_block

          # Gather input values
          input_values = {}
          component.inputs.each do |name, wire|
            input_values[name] = wire.get
          end
          # Also include current output values (for combinational outputs derived from sequential state)
          component.outputs.each do |name, wire|
            input_values[name] ||= wire.get
          end
          # Include internal signals (wires) that connect subcomponents
          if component.respond_to?(:internal_signals) && component.internal_signals
            component.internal_signals.each do |name, wire|
              input_values[name] ||= wire.get
            end
          end

          # Create context and evaluate
          context = component.simulation_context_for(@_behavior_block) do
            BehaviorContext.new(self, parameters: component.parameter_values)
          end
          context.component = component  # Pass component for memory access
          outputs = context.evaluate_for_simulation(input_values, &@_behavior_block.block)

          # Set output and internal signal values
          outputs.each do |name, value|
            if component.outputs[name]
              component.out_set(name, value)
            elsif component.internal_signals&.key?(name)
              component.internal_signals[name].set(value)
            end
          end
        end
      end
    end
  end
end
