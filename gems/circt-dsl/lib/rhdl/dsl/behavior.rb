# Behavior DSL for unified simulation and synthesis
#
# This module provides a `behavior` block that can be used for both:
# - Simulation: Execute as Ruby code to compute outputs from inputs
# - Synthesis: Build IR/AST for HDL export (Verilog)
#
# Example - Basic combinational logic:
#   class MyAnd
#     include RHDL::DSL
#     include RHDL::DSL::Behavior
#
#     input :a
#     input :b
#     output :y
#
#     behavior do
#       y <= a & b
#     end
#   end
#
# Example - ALU with case_of:
#   behavior do
#     # Local variables become wires
#     sum = local(:sum, a + b + c_in, width: 9)
#
#     # Case with multiple outputs
#     case_of op, width: 8 do |c|
#       c.when(OP_ADD) do
#         result <= sum[7..0]
#         c_out <= sum[8]
#       end
#       c.when(OP_AND) do
#         result <= a & b
#         c_out <= lit(0, width: 1)
#       end
#       c.default do
#         result <= a
#         c_out <= c_in
#       end
#     end
#   end
#
# The same behavior block is used for both simulation and synthesis.

require 'rhdl/support/concern'
require 'set'

require 'rhdl/dsl/bit_range'
require 'rhdl/dsl/branching'
require 'rhdl/dsl/signed'

module RHDL
  module DSL
    module Behavior
      extend RHDL::Support::Concern

      # Execution modes
      SYNTH_MODE = :synthesis

      # Base class for behavior expressions in synthesis mode
      class BehaviorExpr
        include Signed

        attr_reader :width

        def initialize(width: 1)
          @width = width
        end

        def memoize_ir(cache)
          return yield if cache.nil?

          key = ir_cache_key
          return cache[key] if cache.key?(key)

          cache[key] = yield
        end

        def ir_cache_key
          [self.class, object_id]
        end

        def signed_binary(op, other, result_bits)
          operand = other.is_a?(Integer) ? BehaviorLiteral.new(other, width: width) : wrap(other)
          BehaviorBinaryOp.new(op, self, operand, width: result_bits)
        end
        private :signed_binary

        # Bitwise operators
        def &(other)
          BehaviorBinaryOp.new(:&, self, wrap(other), width: result_width(other))
        end

        def |(other)
          BehaviorBinaryOp.new(:|, self, wrap(other), width: result_width(other))
        end

        def ^(other)
          BehaviorBinaryOp.new(:^, self, wrap(other), width: result_width(other))
        end

        def ~
          BehaviorUnaryOp.new(:~, self, width: @width)
        end

        # Arithmetic operators
        def +(other)
          BehaviorBinaryOp.new(:+, self, wrap(other), width: result_width(other) + 1)
        end

        def -(other)
          BehaviorBinaryOp.new(:-, self, wrap(other), width: result_width(other))
        end

        def *(other)
          other_width = other.is_a?(BehaviorExpr) ? other.width : bit_width(other)
          BehaviorBinaryOp.new(:*, self, wrap(other), width: @width + other_width)
        end

        def /(other)
          BehaviorBinaryOp.new(:/, self, wrap(other), width: @width)
        end

        def %(other)
          BehaviorBinaryOp.new(:%, self, wrap(other), width: @width)
        end

        # Shift operators
        def <<(amount)
          BehaviorBinaryOp.new(:<<, self, wrap(amount), width: @width)
        end

        def >>(amount)
          BehaviorBinaryOp.new(:>>, self, wrap(amount), width: @width)
        end

        # Comparison operators (result is 1 bit)
        def ==(other)
          BehaviorBinaryOp.new(:==, self, wrap(other), width: 1)
        end

        def !=(other)
          BehaviorBinaryOp.new(:!=, self, wrap(other), width: 1)
        end

        def <(other)
          BehaviorBinaryOp.new(:<, self, wrap(other), width: 1)
        end

        def >(other)
          BehaviorBinaryOp.new(:>, self, wrap(other), width: 1)
        end

        def <=(other)
          BehaviorBinaryOp.new(:<=, self, wrap(other), width: 1)
        end

        def >=(other)
          BehaviorBinaryOp.new(:>=, self, wrap(other), width: 1)
        end

        # Keep comparisons available when an output overrides <= for assignment.
        alias_method :ule, :<=
        alias_method :uge, :>=

        # Bit selection and slicing
        def [](index)
          if index.is_a?(Range)
            index = BitRange.normalize(index)
            slice_width = (index.begin - index.end).abs + 1
            cache_key = [:range, index.begin, index.end, slice_width]
            expr_access_cache.fetch(cache_key) do
              expr_access_cache[cache_key] = BehaviorSlice.new(self, index, width: slice_width)
            end
          else
            cache_key = [:bit, index]
            expr_access_cache.fetch(cache_key) do
              expr_access_cache[cache_key] = BehaviorBitSelect.new(self, index)
            end
          end
        end

        # Concatenation
        def concat(*others)
          parts = [self] + others.map { |o| wrap(o) }
          total_width = parts.sum(&:width)
          BehaviorConcat.new(parts, width: total_width)
        end

        # Replication
        def replicate(times)
          BehaviorReplicate.new(self, times, width: @width * times)
        end

        def coerce(other)
          raise TypeError, "Expected an integer operand, got #{other.class}" unless other.is_a?(Integer)

          [wrap(other), self]
        end

        # Conditional (ternary) - enables mux-like expressions
        def when_true(condition)
          BehaviorConditional.new(condition, when_true: self)
        end

        protected

        def wrap(other)
          return other if other.is_a?(BehaviorExpr)
          BehaviorLiteral.new(other, width: bit_width(other))
        end

        def result_width(other)
          other_width = other.is_a?(BehaviorExpr) ? other.width : bit_width(other)
          [@width, other_width].max
        end

        def bit_width(value)
          return 1 if value == 0 || value == 1
          value.is_a?(Integer) ? [value.bit_length, 1].max : 1
        end

        def expr_access_cache
          @expr_access_cache ||= {}
        end
      end

      # Literal value in synthesis mode
      class BehaviorLiteral < BehaviorExpr
        attr_reader :value

        def initialize(value, width: nil)
          @value = value
          super(width: width || bit_width(value))
        end

        def to_ir(cache = nil)
          memoize_ir(cache) do
            RHDL::Codegen::CIRCT::IR::Literal.new(value: @value, width: @width)
          end
        end

        def to_dsl_expr
          @value
        end

        private

        def ir_cache_key
          [self.class, @value, @width]
        end

        def bit_width(value)
          return 1 if value == 0 || value == 1
          value.is_a?(Integer) ? [value.bit_length, 1].max : 1
        end
      end

      # Signal reference in synthesis mode
      class BehaviorSignalRef < BehaviorExpr
        attr_reader :name

        def initialize(name, width: 1)
          @name = name
          super(width: width)
        end

        def to_ir(cache = nil)
          bound = cache&.dig(:bindings, @name)
          return bound if bound

          memoize_ir(cache) do
            RHDL::Codegen::CIRCT::IR::Signal.new(name: @name, width: @width)
          end
        end

        def to_dsl_expr
          RHDL::DSL::SignalRef.new(@name, width: @width)
        end

        private

        def ir_cache_key
          [self.class, @name, @width]
        end
      end

      # Binary operation in synthesis mode
      class BehaviorBinaryOp < BehaviorExpr
        attr_reader :op, :left, :right

        def initialize(op, left, right, width: 1)
          @op = op
          @left = left
          @right = right
          super(width: width)
        end

        def to_ir(cache = nil)
          memoize_ir(cache) do
            RHDL::Codegen::CIRCT::IR::BinaryOp.from_dsl(
              op: @op,
              left: @left.to_ir(cache),
              right: @right.to_ir(cache),
              width: @width
            )
          end
        end

        def to_dsl_expr
          RHDL::DSL::BinaryOp.new(@op, @left.to_dsl_expr, @right.to_dsl_expr)
        end
      end

      # Unary operation in synthesis mode
      class BehaviorUnaryOp < BehaviorExpr
        attr_reader :op, :operand

        def initialize(op, operand, width: 1)
          @op = op
          @operand = operand
          super(width: width)
        end

        def to_ir(cache = nil)
          memoize_ir(cache) do
            RHDL::Codegen::CIRCT::IR::UnaryOp.new(op: @op, operand: @operand.to_ir(cache), width: @width)
          end
        end

        def to_dsl_expr
          RHDL::DSL::UnaryOp.new(@op, @operand.to_dsl_expr)
        end
      end

      # Bit selection in synthesis mode
      class BehaviorBitSelect < BehaviorExpr
        attr_reader :base, :index

        def initialize(base, index)
          @base = base
          @index = index
          super(width: 1)
        end

        def to_ir(cache = nil)
          memoize_ir(cache) do
            RHDL::Codegen::CIRCT::IR::Slice.new(base: @base.to_ir(cache), range: @index..@index, width: 1)
          end
        end

        def to_dsl_expr
          RHDL::DSL::BitSelect.new(@base.to_dsl_expr, @index)
        end

        private

        def ir_cache_key
          [self.class, @base.send(:ir_cache_key), @index]
        end
      end

      # Bit slice in synthesis mode
      class BehaviorSlice < BehaviorExpr
        attr_reader :base, :range

        def initialize(base, range, width: nil)
          @base = base
          @range = BitRange.normalize(range)
          super(width: width || (@range.begin - @range.end).abs + 1)
        end

        def to_ir(cache = nil)
          memoize_ir(cache) do
            RHDL::Codegen::CIRCT::IR::Slice.new(base: @base.to_ir(cache), range: @range, width: @width)
          end
        end

        def to_dsl_expr
          RHDL::DSL::BitSlice.new(@base.to_dsl_expr, @range)
        end

        private

        def ir_cache_key
          [self.class, @base.send(:ir_cache_key), @range.begin, @range.end, @width]
        end
      end

      # Concatenation in synthesis mode
      class BehaviorConcat < BehaviorExpr
        attr_reader :parts

        def initialize(parts, width: nil)
          @parts = parts
          super(width: width || parts.sum(&:width))
        end

        def to_ir(cache = nil)
          memoize_ir(cache) do
            RHDL::Codegen::CIRCT::IR::Concat.new(parts: @parts.map { |part| part.to_ir(cache) }, width: @width)
          end
        end

        def to_dsl_expr
          RHDL::DSL::Concatenation.new(@parts.map(&:to_dsl_expr))
        end
      end

      class BehaviorResize < BehaviorExpr
        attr_reader :expr

        def initialize(expr, width:)
          @expr = expr.is_a?(BehaviorExpr) ? expr : BehaviorLiteral.new(expr, width: width)
          super(width: width)
        end

        def to_ir(cache = nil)
          memoize_ir(cache) do
            RHDL::Codegen::CIRCT::IR::Resize.new(expr: @expr.to_ir(cache), width: @width)
          end
        end

        def to_dsl_expr
          @expr.to_dsl_expr
        end
      end

      # Replication in synthesis mode
      class BehaviorReplicate < BehaviorExpr
        attr_reader :expr, :times

        def initialize(expr, times, width: nil)
          @expr = expr
          @times = times
          super(width: width || (expr.width * times))
        end

        def to_ir(cache = nil)
          memoize_ir(cache) do
            part_ir = @expr.to_ir(cache)
            parts = Array.new(@times, part_ir)
            RHDL::Codegen::CIRCT::IR::Concat.new(parts: parts, width: @width)
          end
        end

        def to_dsl_expr
          RHDL::DSL::Replication.new(@expr.to_dsl_expr, @times)
        end
      end

      # Conditional/Mux expression in synthesis mode
      class BehaviorConditional < BehaviorExpr
        attr_reader :condition, :when_true_expr, :when_false_expr

        def initialize(condition, when_true: nil, when_false: nil, width: nil)
          @condition = condition.is_a?(BehaviorExpr) ? condition : BehaviorLiteral.new(condition)
          super(width: width || [Branching.width(when_true), Branching.width(when_false)].max)
          @when_true_expr = arm(when_true)
          @when_false_expr = arm(when_false)
        end

        def otherwise(value)
          value = BehaviorLiteral.new(value) if BehaviorEvaluator.clocked_literal?(value)
          @width = [Branching.width(@when_true_expr), Branching.width(value)].max
          @when_false_expr = arm(value)
          self
        end

        def to_ir(cache = nil)
          memoize_ir(cache) do
            RHDL::Codegen::CIRCT::IR::Mux.new(
              condition: @condition.to_ir(cache),
              when_true: @when_true_expr.to_ir(cache),
              when_false: @when_false_expr&.to_ir(cache) || RHDL::Codegen::CIRCT::IR::Literal.new(value: 0, width: @width),
              width: @width
            )
          end
        end

        private

        def arm(value)
          return value if value.nil? || value.is_a?(BehaviorExpr)

          BehaviorLiteral.new(value, width: @width)
        end
      end

      # Case select expression - maps selector to one of several values
      # Used for lookup-table style case statements
      class BehaviorCaseSelect < BehaviorExpr
        attr_reader :selector, :cases, :default_val

        def initialize(selector, cases, default_val: nil, width: 8)
          @selector = selector.is_a?(BehaviorExpr) ? selector : BehaviorLiteral.new(selector)
          # A grouped label can overlap a later scalar. Preserve the first
          # matching branch, as in the mux chain used for compilation.
          @cases = {}
          cases.each do |labels, value|
            expr = value.is_a?(BehaviorExpr) ? value : BehaviorLiteral.new(value, width: width)
            Array(labels).each { |key| @cases[key] ||= expr }
          end
          @default_val = if default_val
            default_val.is_a?(BehaviorExpr) ? default_val : BehaviorLiteral.new(default_val, width: width)
          else
            BehaviorLiteral.new(0, width: width)
          end
          super(width: width)
        end

        def to_ir(cache = nil)
          memoize_ir(cache) do
            RHDL::Codegen::CIRCT::IR::Case.new(
              selector: @selector.to_ir(cache),
              cases: @cases.transform_keys { |k| k.is_a?(Array) ? k : [k] }
                          .transform_values { |value| value.to_ir(cache) },
              default: @default_val.to_ir(cache),
              width: @width
            )
          end
        end
      end

      # Local variable that becomes a wire in synthesis
      class BehaviorLocal < BehaviorExpr
        attr_reader :name, :expr

        def initialize(name, expr, width:, origin: nil)
          @origin = origin
          @name = name
          @expr = expr.is_a?(BehaviorExpr) ? expr : BehaviorLiteral.new(expr, width: width)
          super(width: width)
        end

        def to_ir(cache = nil)
          memoize_ir(cache) do
            RHDL::Codegen::CIRCT::IR::Signal.new(name: @name, width: @width)
          end
        end

        # Return the assignment that creates this wire
        def wire_assign_ir(cache = nil)
          RHDL::Codegen::CIRCT::IR::Assign.new(
            target: @name,
            expr: @expr.to_ir(cache), origin: @origin
          )
        end

        private

        def ir_cache_key
          [self.class, @name, @width]
        end
      end

      # Memory read expression for synthesis
      class BehaviorMemoryRead < BehaviorExpr
        attr_reader :memory_name, :addr

        def initialize(memory_name, addr, width:)
          @memory_name = memory_name
          @addr = addr.is_a?(BehaviorExpr) ? addr : BehaviorLiteral.new(addr)
          super(width: width)
        end

        def to_ir(cache = nil)
          memoize_ir(cache) do
            RHDL::Codegen::CIRCT::IR::MemoryRead.new(
              memory: @memory_name,
              addr: @addr.to_ir(cache),
              width: @width
            )
          end
        end

        private

        def ir_cache_key
          [self.class, @memory_name, @addr.send(:ir_cache_key), @width]
        end
      end

      # Keep the input width until after the reduction. Its result is always one bit.
      module Reductions
        %i[reduce_and reduce_or reduce_xor].each do |op|
          define_method(op) do |signal|
            operand = signal.is_a?(BehaviorExpr) ? signal : BehaviorLiteral.new(signal)
            BehaviorUnaryOp.new(op, operand, width: 1)
          end
        end
      end

      # Assignment collector for behavior blocks
      class BehaviorAssignment
        attr_reader :target, :expr, :origin

        def initialize(target, expr, origin = nil)
          @origin = origin
          @target = target
          @expr = expr
        end
      end

      class BehaviorBranchValue < BehaviorExpr
        include Branching::OrderedWrites

        def initialize(assignments, name, width)
          super(width: width)
          @assignments = assignments
          @name = name
        end
      end

      # Proxy for output signals that captures assignments
      class BehaviorOutputProxy < BehaviorSignalRef
        attr_reader :assignments

        def initialize(name, width: 1, context: nil)
          super(name, width: width)
          @context = context
          @assignments = []
        end

        # The <= operator for assignments
        def <=(expr)
          origin = @context.source_origin if @context&.synthesis?
          if expr.is_a?(Integer) && expr.negative?
            expr = BehaviorLiteral.new(expr, width: BehaviorEvaluator.clocked_literal?(expr) ? nil : @width)
          end
          assignment = BehaviorAssignment.new(self, expr.is_a?(BehaviorExpr) ? expr : BehaviorLiteral.new(expr), origin)
          @context&.record_assignment(assignment)
          assignment
        end
      end

      # Context for evaluating behavior blocks
      class BehaviorContext
        attr_reader :mode, :assignments, :component_class, :locals, :proxies, :parameters

        def initialize(component_class, parameters: {})
          @parameters = parameters
          @component_class = component_class
          @assignments = []
          @locals = []
          @proxies = {}
        end

        def synthesis_mode!
          @mode = SYNTH_MODE
          @branch_origins = {}
          @assignments.clear
          @locals.clear
          self
        end

        def synthesis?
          @mode == SYNTH_MODE
        end

        # Keep source capture out of simulation and the minimal interpreter.
        def source_origin
          return unless respond_to?(:caller_locations, true)

          site = caller_locations(2, 1)&.first
          [site.absolute_path || site.path, site.lineno] if site
        end

        def record_assignment(assignment)
          @assignments << assignment
        end

        def capture_branch
          outer = @assignments
          @assignments = []
          yield
          values = {}
          @assignments.each do |assignment|
            name = assignment.target.name
            @branch_origins[name] = assignment.origin if assignment.origin
            values[name] = assignment.expr
          end
          return values if values.size == @assignments.size

          writes = @assignments.map do |a|
            { target: a.target.name, width: a.target.width, expr: a.expr }
          end
          values.each_key { |name| values[name] = BehaviorBranchValue.new(writes, name, @proxies[name].width) }
          values
        ensure
          @assignments = outer
        end

        def record_branch(target, expr)
          record_assignment(BehaviorAssignment.new(target, expr, @branch_origins&.[](target.name)))
        end

        def record_local(local_var)
          @locals << local_var
        end

        def self.each_signal(component, parameters)
          component._ports(parameters).each { |port| yield port.name, port.width, port.direction == :out }
          component._signals(parameters).each { |signal| yield signal.name, signal.width, true }
        end

        def build_proxy(name, width, writable)
          if writable
            BehaviorOutputProxy.new(name, width: width, context: self)
          else
            BehaviorSignalRef.new(name, width: width)
          end
        end

        # Create signal proxies for the behavior block
        def create_proxies
          @proxies = {}
          BehaviorContext.each_signal(@component_class, @parameters) do |name, width, writable|
            @proxies[name] = build_proxy(name, width, writable)
          end
          @proxies
        end

        # Evaluate for synthesis - returns hash with wires, wire_assigns, and output_assigns
        def evaluate_for_synthesis(&block)
          RHDL::DSL.require_compiler!
          synthesis_mode!
          proxies = create_proxies

          # Execute the block to collect assignments
          BehaviorEvaluator.new(self, proxies).evaluate(&block)

          ir_cache = {}

          # Convert to IR with locals as wires
          {
            wires: @locals.map { |l| RHDL::Codegen::CIRCT::IR::Net.new(name: l.name, width: l.width) },
            wire_assigns: @locals.map { |local| local.wire_assign_ir(ir_cache) },
            output_assigns: @assignments.map do |assignment|
              RHDL::Codegen::CIRCT::IR::Assign.new(
                target: assignment.target.name,
                expr: resize_to_target(assignment.expr.to_ir(ir_cache), assignment.target.width),
                origin: assignment.origin
              )
            end
          }
        end

        private

        def resize_to_target(ir_expr, target_width)
          return ir_expr if ir_expr.width == target_width
          RHDL::Codegen::CIRCT::IR::Resize.new(expr: ir_expr, width: target_width)
        end
      end

      # Evaluator that provides the DSL context for behavior blocks
      class BehaviorEvaluator
        include Reductions
        include Branching

        def initialize(context, proxies, readers: nil)
          @context = context
          @proxies = proxies
          @locals = {}

          if readers
            extend(readers)
          else
            @proxies.each do |name, proxy|
              define_singleton_method(name) { proxy }
            end
          end
        end

        def capture_branch(&block)
          @context.capture_branch { instance_eval(&block) }
        end

        def write_branch(name)
          target = @proxies.fetch(name)
          @context.record_branch(target, yield(target.width))
        end
        private :capture_branch, :write_branch

        # Operator chains such as (a + b).when_true(sel).otherwise(-1)
        # have no reference to their evaluator. Scope the old clocked
        # literal rule to this block, including nested elaboration.
        def self.literal_scope
          Object.const_defined?(:Thread) ? Thread.current : (@worker_scope ||= {})
        end

        def self.clocked_literal?(value)
          value.is_a?(Integer) && value.negative? && literal_scope[:rhdl_clocked_literals]
        end

        def evaluate(clocked: false, &block)
          scope = BehaviorEvaluator.literal_scope
          previous = scope[:rhdl_clocked_literals]
          scope[:rhdl_clocked_literals] = clocked
          instance_eval(&block)
        ensure
          scope[:rhdl_clocked_literals] = previous
        end

        # Helper for conditional expressions
        def mux(condition, when_true, when_false)
          BehaviorConditional.new(condition, when_true: when_true, when_false: when_false)
        end

        def port_width(name)
          @proxies[name.to_sym]&.width || 1
        end

        def input_val(name)
          value = @proxies[name.to_sym]
          value && !value.is_a?(BehaviorOutputProxy) ? value : 0
        end

        def output_set(name, value)
          target = @proxies[name.to_sym]
          target <= value if target.is_a?(BehaviorOutputProxy)
        end

        def each_bit(signal)
          signal.width.times { |i| yield signal[i], i }
        end

        def param(name)
          @context.parameters.fetch(name) { @context.component_class.resolve_codegen_parameters({}).fetch(name) }
        end

        # Helper for creating literal values with explicit width
        def lit(value, width:)
          BehaviorLiteral.new(value & ((1 << width) - 1), width: width)
        end

        # Helper for concatenation
        def cat(*signals)
          parts = signals.map { |s| s.is_a?(BehaviorExpr) ? s : BehaviorLiteral.new(s) }
          BehaviorConcat.new(parts)
        end

        # Define a local variable (becomes a wire in synthesis)
        def local(name, expr, width: nil)
          wrapped = expr.is_a?(BehaviorExpr) ? expr : BehaviorLiteral.new(expr)
          w = width || wrapped.width
          origin = @context.source_origin if @context.synthesis?
          local_var = BehaviorLocal.new(name, wrapped, width: w, origin: origin)
          @locals[name] = local_var

          # Make it available as a method
          define_singleton_method(name) { local_var }

          # Record the wire assignment
          @context.record_local(local_var)

          local_var
        end

        # Case expression for a single selected value
        def case_expr(selector, cases, default: nil, width:)
          BehaviorCaseSelect.new(selector, cases, default_val: default, width: width)
        end

        # Simple if-else for single expression
        def if_else(condition, then_expr, else_expr)
          mux(condition, then_expr, else_expr)
        end

        # Case select - lookup table style case statement
        # Returns a BehaviorCaseSelect expression for synthesis, or evaluates for simulation
        # Usage: case_select(op, { 0 => a + b, 1 => a - b, 2 => a & b }, default: 0)
        def case_select(selector, cases, default: 0)
          BehaviorCaseSelect.new(selector, cases, default_val: default, width: Branching.case_width(cases, default))
        end

        # Memory read expression for use in behavior blocks
        # Creates a BehaviorMemoryRead that generates IR::MemoryRead for synthesis
        # @param memory_name [Symbol] The memory array name
        # @param addr [BehaviorExpr, Integer] The address expression
        # @param width [Integer] Optional width override (default: 8)
        def mem_read_expr(memory_name, addr, width: 8)
          BehaviorMemoryRead.new(memory_name, addr, width: width)
        end
      end

      # Behavior block definition stored at class level
      class BehaviorBlock
        attr_reader :block, :options

        def initialize(block, **options)
          @block = block
          @options = options
        end
      end

      class_methods do
        # Define a behavior block for the component
        #
        # @example Basic combinational logic
        #   behavior do
        #     y <= a & b
        #   end
        #
        # @example Multiple outputs
        #   behavior do
        #     sum <= a + b
        #     carry <= (a & b) | (a & cin) | (b & cin)
        #   end
        #
        def behavior(**options, &block)
          @_behavior_block = BehaviorBlock.new(block, **options)
        end

        def _behavior_block
          @_behavior_block
        end

        # Check if a behavior block is defined
        def behavior_defined?
          !@_behavior_block.nil?
        end

        # Execute behavior block for synthesis - returns IR assigns
        def execute_behavior_for_synthesis
          return [] unless @_behavior_block

          context = BehaviorContext.new(self)
          context.evaluate_for_synthesis(&@_behavior_block.block)
        end

        # Get the behavior block as DSL expressions (for existing export pipeline)
        def behavior_to_dsl_assignments
          return [] unless @_behavior_block

          context = BehaviorContext.new(self)
          context.synthesis_mode!
          proxies = context.create_proxies

          # Execute the block to collect assignments
          evaluator = BehaviorEvaluator.new(context, proxies)
          evaluator.evaluate(&@_behavior_block.block)

          # Convert to DSL Assignment objects
          context.assignments.map do |assignment|
            RHDL::DSL::Assignment.new(
              assignment.target.to_dsl_expr,
              assignment.expr.to_dsl_expr
            )
          end
        end
      end
    end
  end
end
