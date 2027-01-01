# frozen_string_literal: true

require 'rhdl/dsl/branching'

module RHDL
  module Synth
    # Context for evaluating behavior blocks in synthesis mode
    # Generates IR expressions instead of computing values
    class Context
      include RHDL::DSL::Branching
      attr_reader :assignments, :locals

      # @param component_class [Class] The component class
      # @param parameters [Hash] Instance parameters to override defaults (e.g., {width: 8})
      def initialize(component_class, parameters: {})
        @component_class = component_class
        @assignments = []
        @origins = {}
        @locals = []
        @port_widths = {}
        @port_directions = {}
        @vec_defs = {}
        @vector_wires = {}
        @parameters = parameters

        # Build resolved parameter values (defaults + overrides)
        param_defs = component_class._parameter_defs
        @resolved_params = param_defs.merge(parameters)

        # Helper to resolve parameterized widths
        resolve_width = ->(raw_width) do
          raw_width.is_a?(Symbol) ? (@resolved_params[raw_width] || 1) : raw_width
        end

        # Build port width map with resolved parameterized widths
        ports = component_class.resolved_port_defs(@resolved_params)
        ports.each do |p|
          @port_widths[p[:name]] = resolve_width.call(p[:width])
          @port_directions[p[:name]] = p[:direction]
        end
        component_class._signal_defs.each do |s|
          @port_widths[s[:name]] = resolve_width.call(s[:width])
        end

        # Create accessor methods for all ports and signals with resolved widths
        ports.each do |p|
          resolved_width = resolve_width.call(p[:width])
          if p[:direction] == :out
            define_singleton_method(p[:name]) { OutputProxy.new(p[:name], resolved_width, self) }
          else
            define_singleton_method(p[:name]) { SignalProxy.new(p[:name], resolved_width) }
          end
        end
        component_class._signal_defs.each do |s|
          resolved_width = resolve_width.call(s[:width])
          define_singleton_method(s[:name]) { OutputProxy.new(s[:name], resolved_width, self) }
        end

        # Create accessor methods for Vecs
        component_class._vec_defs.each do |vd|
          count = resolve_width.call(vd[:count])
          width = resolve_width.call(vd[:width])
          @vec_defs[vd[:name]] = { count: count, width: width, direction: vd[:direction] }

          vec_name = vd[:name]
          define_singleton_method(vec_name) { VecProxy.new(vec_name, @vec_defs[vec_name], self) }
          next if vd[:direction]

          count.times do |i|
            name = :"#{vec_name}_#{i}"
            raise ArgumentError, "Conflicting vector signal #{name}" if @port_widths.key?(name)

            @vector_wires[name] = @port_widths[name] = width
            define_singleton_method(name) { OutputProxy.new(name, width, self) }
          end
        end
        component_class._bundle_defs.each do |bd|
          bundle = BundleProxy.new(bd, self)
          define_singleton_method(bd[:name]) { bundle }
        end
      end

      def evaluate(&block)
        @assignments.clear
        @origins.clear
        @locals.clear
        instance_eval(&block)
      end

      def record_assignment(target_name, target_width, expr, site: nil)
        site ||= caller_locations(2, 1)&.first if respond_to?(:caller_locations, true)
        @origins[target_name] = [site.absolute_path || site.path, site.lineno] if site
        @assignments << { target: target_name, width: target_width, expr: expr }
      end

      # Define a local variable (becomes a wire in synthesis)
      def local(name, expr, width: nil)
        wrapped = wrap_expr(expr)
        w = width || wrapped.width
        local_var = Local.new(name, wrapped, w)
        site = caller_locations(1, 1)&.first if respond_to?(:caller_locations, true)
        @origins[name] = [site.absolute_path || site.path, site.lineno] if site
        @locals << local_var

        # Define accessor method for this local
        define_singleton_method(name) { local_var }

        local_var
      end

      # Convert collected assignments to IR with local wires
      def to_ir_assigns
        ir_cache = {}

        # First, create wire assignments for locals
        wire_assigns = @locals.map do |local_var|
          ir_expr = local_var.expr.to_ir(ir_cache)
          ir_expr = resize_ir(ir_expr, local_var.width) if ir_expr.width != local_var.width
          RHDL::Codegen::CIRCT::IR::Assign.new(target: local_var.name, expr: ir_expr, origin: @origins[local_var.name])
        end

        # A combinational block can assign a default and then override it.
        # Reads between writes see the previous, width-limited expression.
        # After the final write, preserve the named wire in subsequent uses.
        remaining = @assignments.map { |a| a[:target] }.tally
        intermediate = {}
        outputs = {}
        @assignments.each do |assignment|
          target = assignment[:target]
          width = assignment[:width]
          expr = assignment[:expr].to_ir(ir_cache)
          expr = resize_ir(expr, width) if expr.width != width
          remaining[target] -= 1
          if remaining[target].positive?
            intermediate[target] = expr
          else
            outputs[target] = RHDL::Codegen::CIRCT::IR::Assign.new(target: target, expr: expr, origin: @origins[target])
            next unless intermediate.delete(target)
          end

          # Cached expressions can depend on a just-rebound signal.
          ir_cache = { bindings: intermediate }
        end

        wire_assigns + outputs.values
      end

      # Internal vector lanes are named wires, just like locals.
      def wire_declarations
        wires = @locals.map do |local_var|
          RHDL::Codegen::CIRCT::IR::Net.new(name: local_var.name, width: local_var.width)
        end
        @vector_wires.each do |name, width|
          wires << RHDL::Codegen::CIRCT::IR::Net.new(name: name, width: width)
        end
        wires
      end

      # Helper for conditional expressions (mux)
      def mux(condition, when_true, when_false)
        cond = wrap_expr(condition)
        true_expr = wrap_expr(when_true)
        false_expr = wrap_expr(when_false)
        width = [true_expr.width, false_expr.width].max
        Mux.new(cond, true_expr, false_expr, width)
      end

      # Match the interpreter's bit pattern before signedness is inferred.
      def lit(value, width:)
        Literal.new(value & ((1 << width) - 1), width)
      end

      # Helper for concatenation
      def cat(*signals)
        parts = signals.map { |s| wrap_expr(s) }
        total_width = parts.sum(&:width)
        Concat.new(parts, total_width)
      end

      # Simple if-else for single expression
      def if_else(condition, then_expr, else_expr)
        mux(condition, then_expr, else_expr)
      end

      # Use the same elaborated binding for proxies and explicit param() reads.
      def param(name)
        return @resolved_params[name] if @resolved_params.key?(name)

        # Fall back to inferred common parameter defaults.
        case name
        when :width
          # Look for common width parameter from resolved ports
          out_port = @component_class._ports.find { |p| p.direction == :out && p.width > 1 }
          out_port ? out_port.width : 1
        when :input_count
          @component_class._ports.count { |p| p.direction == :in && p.name.to_s.start_with?('in') }
        else
          nil
        end
      end

      # Get the width of a port (uses class-level definitions)
      def port_width(name)
        @port_widths[name] || 1
      end

      def input_val(name)
        key = name.to_sym
        return 0 unless @port_directions[key] == :in

        SignalProxy.new(key, port_width(key))
      end

      def output_set(name, value)
        key = name.to_sym
        return unless @port_directions[key] == :out

        record_assignment(key, port_width(key), wrap_expr(value))
      end

      def each_bit(signal)
        signal.width.times { |i| yield signal[i], i }
      end

      # Reduction OR - any bit set
      def reduce_or(signal)
        wrapped = wrap_expr(signal)
        UnaryOp.new(:reduce_or, wrapped, 1)
      end

      # Reduction AND - all bits set
      def reduce_and(signal)
        wrapped = wrap_expr(signal)
        UnaryOp.new(:reduce_and, wrapped, 1)
      end

      # Reduction XOR - parity
      def reduce_xor(signal)
        wrapped = wrap_expr(signal)
        UnaryOp.new(:reduce_xor, wrapped, 1)
      end

      # Case select - generates nested mux chain for synthesis
      # Usage: case_select(op, { 0 => a + b, 1 => a - b }, default: 0)
      def case_select(selector, cases, default: 0)
        case_expr(selector, cases, default: default, width: nil)
      end

      # Case expression helper used by raised imported source. Supports scalar
      # keys and grouped keys like { [2, 3] => expr }.
      def case_expr(selector, cases, default: 0, width:)
        sel = wrap_expr(selector)
        result = wrap_expr(default)
        inferred_width = result.width

        cases.reverse_each do |raw_keys, expr|
          wrapped = wrap_expr(expr)
          inferred_width = [inferred_width, wrapped.width].max
          Array(raw_keys).reverse_each do |value|
            # Labels compare as integers. Truncating them to a literal would
            # make an unreachable branch alias an unsigned selector value.
            next if value.negative? || value.bit_length > sel.width

            cond = BinaryOp.new(:==, sel, Literal.new(value, sel.width), 1)
            result = Mux.new(cond, wrapped, result, width || inferred_width)
          end
        end

        # Empty or unreachable cases still contribute to the result type.
        width ||= inferred_width
        return result if result.width == width
        return result[width - 1..0] if result.width > width

        cat(lit(0, width: width - result.width), result)
      end

      # Memory read expression for use in behavior blocks
      # Creates a MemoryRead that generates IR::MemoryRead for synthesis
      # @param memory_name [Symbol] The memory array name
      # @param addr [Expr, Integer] The address expression
      # @param width [Integer] Optional width override (default: 8)
      def mem_read_expr(memory_name, addr, width: 8)
        addr_expr = wrap_expr(addr)
        MemoryRead.new(memory_name, addr_expr, width)
      end

      private

      def capture_branch(&block)
        outer = @assignments
        @assignments = []
        instance_eval(&block)
        values = @assignments.to_h { |assignment| [assignment[:target], assignment[:expr]] }
        return values if values.size == @assignments.size

        # Keep the ordered writes until lowering. Taking only the last write
        # here would turn the unselected lanes of an update into self loops.
        values.keys.to_h do |name|
          [name, BranchValue.new(@assignments, name, @port_widths.fetch(name))]
        end
      ensure
        @assignments = outer
      end

      def write_branch(name)
        width = @port_widths.fetch(name)
        # record_assignment captured the source line inside each arm. Keep
        # that origin instead of replacing it with the branch builder's site.
        @assignments << { target: name, width: width, expr: yield(width) }
      end

      def wrap_expr(expr)
        case expr
        when Expr
          expr
        when Integer
          Literal.new(expr, expr == 0 ? 1 : expr.bit_length)
        else
          expr
        end
      end

      def resize_ir(ir_expr, target_width)
        RHDL::Codegen::CIRCT::IR::Resize.new(expr: ir_expr, width: target_width)
      end
    end

    # A branch with defaults followed by overrides must see its own defaults
    # and the bindings in effect on entry, without changing its sibling arms.
    class BranchValue < Expr
      def initialize(assignments, name, width)
        super(width)
        @assignments = assignments
        @name = name
      end

      def to_ir(cache = nil)
        cache ||= {}
        bindings = cache[[self.class, @assignments.object_id]] ||= begin
          values = cache.fetch(:bindings, {}).dup
          @assignments.each do |write|
            expr = write[:expr].to_ir(bindings: values)
            if expr.width != write[:width]
              expr = RHDL::Codegen::CIRCT::IR::Resize.new(expr: expr, width: write[:width])
            end
            values[write[:target]] = expr
          end
          values
        end
        bindings.fetch(@name)
      end
    end

    # Local variable expression for synthesis
    class Local < Expr
      attr_reader :name, :expr

      def initialize(name, expr, width)
        super(width)
        @name = name
        @expr = expr
      end

      def to_ir(cache = nil)
        memoize_ir(cache) do
          RHDL::Codegen::CIRCT::IR::Signal.new(name: @name, width: @width)
        end
      end

      private

      def ir_cache_key
        [self.class, @name, @width]
      end
    end

    # Refer to the same flattened pins for dotted and direct bundle access.
    class BundleProxy
      def initialize(definition, context)
        @fields = {}
        @directions = {}
        definition[:bundle_class].fields.each do |field|
          @fields[field.name] = context.public_send(:"#{definition[:name]}_#{field.name}")
          @directions[field.name] = definition[:flipped] ? field.flipped_direction : field.direction
        end
      end

      def method_missing(name, *args, &block)
        return @fields.fetch(name) if field?(name)

        super
      end

      def respond_to_missing?(name, include_private = false)
        field?(name) || super
      end

      def field?(name) = @fields.key?(name)
      def field_direction(name) = @directions[name]
      def to_h = @fields.dup
    end

    # Proxy for Vec access in behavior blocks (synthesis mode)
    # Generates mux trees for hardware-indexed access
    class VecProxy
      attr_reader :name, :vec_def, :context

      def initialize(name, vec_def, context)
        @name = name
        @vec_def = vec_def
        @context = context
      end

      # Access element by index
      # Constant index: returns reference to flattened port
      # Hardware index: generates mux tree
      def [](index)
        if index.is_a?(Integer)
          SignalProxy.new(lane_name(index), element_width)
        else
          # Hardware index - generate mux expression
          VecAccess.new(@name, @vec_def, index, @context)
        end
      end

      def []=(index, value)
        raise ArgumentError, "Cannot drive input vector #{@name}" if @vec_def[:direction] == :input

        site = caller_locations(1, 1).first
        expr = value.is_a?(Integer) ? @context.lit(value, width: element_width) : value
        if index.is_a?(Integer) || count == 1
          @context.record_assignment(lane_name(count == 1 ? 0 : index), element_width, expr, site: site)
          return
        end

        # Dynamic updates retain earlier assignments on other lanes. Without
        # an explicit default those lanes would require implicit storage.
        driven = @context.assignments.to_h { |assignment| [assignment[:target], true] }
        count.times do |i|
          name = lane_name(i)
          unless driven[name]
            raise ArgumentError, "Dynamic write to #{@name} needs a combinational default for #{name}"
          end

          selected = i == count - 1 ? index >= i : index == i
          driver = @context.mux(selected, expr, self[i])
          @context.record_assignment(name, element_width, driver, site: site)
        end
      end

      def each
        count.times { |i| yield self[i] }
      end

      def each_with_index
        count.times { |i| yield self[i], i }
      end

      def count
        @vec_def[:count]
      end
      alias length count

      def element_width
        @vec_def[:width]
      end

      private

      def lane_name(index)
        :"#{@name}_#{index.clamp(0, count - 1)}"
      end
    end

    # Represents a hardware-indexed Vec access for synthesis
    # Generates a mux tree selecting from all elements
    class VecAccess < Expr
      attr_reader :vec_name, :vec_def, :index

      def initialize(vec_name, vec_def, index, context)
        super(vec_def[:width])
        @vec_name = vec_name
        @vec_def = vec_def
        @index = index
        @context = context
      end

      def to_ir(cache = nil)
        memoize_ir(cache) do
          # Use normal signal reads so an indexed lookup between two writes
          # observes the earlier assignment, including its width truncation.
          lanes = VecProxy.new(@vec_name, @vec_def, @context)
          last = lanes.count - 1
          choices = (0...last).to_h { |i| [i, lanes[i]] }
          selector = @index.respond_to?(:to_ir) ? @index : SignalProxy.new(@index.to_sym, index_width)
          @context.case_expr(selector, choices, default: lanes[last], width: width).to_ir(cache)
        end
      end

      private

      def index_width
        (@vec_def[:count] - 1).bit_length.clamp(1, 32)
      end
    end
  end
end
