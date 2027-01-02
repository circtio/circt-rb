# frozen_string_literal: true

require_relative 'value_proxy'
require 'rhdl/dsl/branching'

module RHDL
  module Sim
    # Context for evaluating behavior blocks in simulation mode
    class BehaviorContext
      include RHDL::DSL::Branching
      attr_reader :proxy_pool

      def initialize(component)
        @component = component
        @assignments = Sim.identity_hash
        @locals = {}
        @proxy_pool = ProxyPoolAccessor.pool

        # Create accessor methods for all inputs and outputs
        component.inputs.each do |name, wire|
          define_singleton_method(name) { SignalProxy.new(name, wire, :input, self) }
        end
        component.outputs.each do |name, wire|
          define_singleton_method(name) { OutputProxy.new(name, wire, self) }
        end
        component.internal_signals.each do |name, wire|
          define_singleton_method(name) { OutputProxy.new(name, wire, self) }
        end

        # Create accessor methods for Vecs
        if component.instance_variable_defined?(:@vecs) && component.instance_variable_get(:@vecs)
          component.instance_variable_get(:@vecs).each do |name, vec_inst|
            define_singleton_method(name) { VecProxy.new(vec_inst, self) }
          end
        end

        # Create accessor methods for Bundles
        if component.instance_variable_defined?(:@bundles) && component.instance_variable_get(:@bundles)
          component.instance_variable_get(:@bundles).each do |name, bundle_inst|
            define_singleton_method(name) { BundleProxy.new(bundle_inst, self) }
          end
        end
      end

      def evaluate(&block)
        @proxy_pool = ProxyPoolAccessor.pool
        @assignments.clear
        @locals.clear
        instance_eval(&block)

        # Publish only the final value of each combinational driver.
        @assignments.each { |wire, value| wire.set(value) }

        # Release pooled proxies back to pool
        @proxy_pool.release_all
      end

      def record_assignment(wire, value)
        @assignments[wire] = value & MaskCache.mask(wire.width)
      end

      def assigned_value(wire)
        @assignments.fetch(wire) do
          @outer_assignments&.reverse_each { |outer| return outer[wire] if outer.key?(wire) }
          wire.get
        end
      end

      # Access component instance variables (e.g., @width, @input_count)
      def param(name)
        @component.instance_variable_get(:"@#{name}")
      end

      # Get the actual runtime width of a port
      def port_width(name)
        wire = @component.inputs[name] || @component.outputs[name]
        wire&.width || 1
      end

      # Sequential component support: access state variable
      def state
        @component.instance_variable_get(:@state) || 0
      end

      # Sequential component support: set state variable
      def set_state(value)
        @component.instance_variable_set(:@state, value)
      end

      # Sequential component support: check for rising clock edge
      def rising_edge?(clock_name = :clk)
        return false unless @component.respond_to?(:rising_edge?)
        @component.rising_edge?
      end

      # Memory component support: read from memory array
      def mem_read(index, array_name = :memory)
        mem = @component.instance_variable_get(:"@#{array_name}")
        return 0 unless mem
        idx = resolve_value(index)
        mem[idx] || 0
      end

      # Memory component support: write to memory array
      def mem_write(index, value, array_name = :memory)
        mem = @component.instance_variable_get(:"@#{array_name}")
        return unless mem
        idx = resolve_value(index)
        val = resolve_value(value)
        mem[idx] = val
      end

      # Set stack pointer (for Stack component)
      def set_sp(value)
        @component.instance_variable_set(:@sp, resolve_value(value))
      end

      # Generic state variable access (for components with multiple state vars like FIFO)
      def get_var(name)
        @component.instance_variable_get(:"@#{name}") || 0
      end

      def set_var(name, value)
        @component.instance_variable_set(:"@#{name}", resolve_value(value))
      end

      # Dynamic input access by name
      def input_val(name)
        wire = @component.inputs[name.to_sym]
        return 0 unless wire
        wire.value
      end

      # Dynamic output assignment by name
      def output_set(name, value)
        wire = @component.outputs[name.to_sym]
        return unless wire
        record_assignment(wire, resolve_value(value))
      end

      # Get memory array size
      def mem_size(array_name = :memory)
        mem = @component.instance_variable_get(:"@#{array_name}")
        mem&.size || 0
      end

      # Create a range-based iteration for synthesis-friendly loops
      # Usage: each_bit(a) { |bit, i| ... }
      def each_bit(signal, &block)
        val = resolve_value(signal)
        w = signal.respond_to?(:width) ? signal.width : port_width(signal)
        w.times { |i| yield((val >> i) & 1, i) }
      end

      # Reductions produce a one-bit expression, including when nested
      # inside an inversion, concatenation or explicit resize.
      def reduce_or(signal)
        val = resolve_value(signal)
        ValueProxy.create(val != 0 ? 1 : 0, 1, self)
      end

      def reduce_and(signal)
        w = signal.respond_to?(:width) ? signal.width : 8
        mask = MaskCache.mask(w)
        val = resolve_value(signal)
        ValueProxy.create((val & mask) == mask ? 1 : 0, 1, self)
      end

      def reduce_xor(signal)
        val = resolve_value(signal)
        count = 0
        while val > 0
          count += val & 1
          val >>= 1
        end
        ValueProxy.create(count & 1, 1, self)
      end

      # Define a local variable (becomes a wire in synthesis)
      def local(name, expr, width: nil)
        value, expression_width = resolve_value_with_width(expr)
        w = width || [expression_width, 1].max
        masked_value = value & MaskCache.mask(w)

        # Store the local and make it accessible
        local_var = LocalProxy.new(name, masked_value, w, self)
        @locals[name] = local_var

        # Reused contexts bind the name once and read its current value.
        @local_accessors ||= {}
        @local_accessors[name] ||= define_singleton_method(name) { @locals[name] }

        local_var
      end

      # Helper for conditional expressions (mux)
      # Returns a LocalProxy to ensure subsequent operations work correctly
      def mux(condition, when_true, when_false)
        width = [DSL::Branching.width(when_true), DSL::Branching.width(when_false)].max
        selected = resolve_value(condition) != 0 ? when_true : when_false
        LocalProxy.new(nil, arm_value(selected, width), width, self)
      end

      # Helper for creating literal values with explicit width
      # Returns a LocalProxy so operators work with other proxies
      def lit(value, width:)
        masked_value = value & MaskCache.mask(width)
        LocalProxy.new(nil, masked_value, width, self)
      end

      # Helper for concatenation
      # Returns a LocalProxy to ensure subsequent operations work correctly
      def cat(*signals)
        result = 0
        total_width = 0
        signals.reverse.each do |sig|
          val, width = resolve_value_with_width(sig)
          result |= ((val & MaskCache.mask(width)) << total_width)
          total_width += width
        end
        LocalProxy.new(nil, result, total_width, self)
      end

      # Simple if-else for single expression
      def if_else(condition, then_expr, else_expr)
        mux(condition, then_expr, else_expr)
      end

      # Case select - lookup table style case statement
      # Usage: case_select(op, { 0 => a + b, 1 => a - b, 2 => a & b }, default: 0)
      def case_select(selector, cases, default: 0)
        case_expr(selector, cases, default: default, width: DSL::Branching.case_width(cases, default))
      end

      # Case expression helper used by raised imported source. Supports grouped
      # keys like { [2, 3] => expr } as well as scalar keys.
      def case_expr(selector, cases, default: 0, width:)
        sel_val, sel_width = resolve_value_with_width(selector)
        sel_val &= MaskCache.mask(sel_width)
        match = cases.find { |keys, _| keys.is_a?(Array) ? keys.include?(sel_val) : keys == sel_val }
        ValueProxy.create(arm_value(match ? match.last : default, width), width, self)
      end

      # Memory read expression - reads from memory array using address expression
      # For simulation, this directly reads from the component's memory array
      # @param memory_name [Symbol] The memory array name
      # @param addr [Object] The address expression
      # @param width [Integer] The data width (unused in simulation but needed for consistency)
      def mem_read_expr(memory_name, addr, width: 8)
        addr_val = resolve_value(addr)
        if @component.respond_to?(:mem_read)
          @component.mem_read(memory_name, addr_val)
        else
          # Fallback: try to read from _memory_arrays
          arrays = @component.instance_variable_get(:@_memory_arrays)
          if arrays && arrays[memory_name]
            arrays[memory_name][addr_val] || 0
          else
            0
          end
        end
      end

      private

      # A sized value wraps before zero extension. Raw integers are fitted
      # to the width of the whole choice, including negative constants.
      def arm_value(arm, width)
        return arm & MaskCache.mask(width) if arm.is_a?(Integer)

        value, branch_width = resolve_value_with_width(arm)
        value & MaskCache.mask([branch_width, width].min)
      end

      def capture_branch(&block)
        (@outer_assignments ||= []) << @assignments
        @assignments = Sim.identity_hash
        instance_eval(&block)
        @assignments
      ensure
        @assignments = @outer_assignments.pop
      end

      def write_branch(wire)
        record_assignment(wire, resolve_value(yield(wire.width)))
      end

      def resolve_value(sig)
        case sig
        when SignalProxy, ValueProxy
          sig.value
        when Integer
          sig
        when TrueClass
          1
        when FalseClass
          0
        else
          sig.respond_to?(:value) ? sig.value : sig.to_i
        end
      end

      def resolve_value_with_width(sig)
        case sig
        when SignalProxy, ValueProxy
          [sig.value, sig.width]
        when Integer
          [sig, sig == 0 ? 1 : sig.bit_length]
        when TrueClass
          [1, 1]
        when FalseClass
          [0, 1]
        else
          # Fallback: check if it has value and width methods
          if sig.respond_to?(:value) && sig.respond_to?(:width)
            [sig.value, sig.width]
          else
            [sig.to_i, 8]
          end
        end
      end
    end

    # A named local and its named slices outlive a single evaluation.
    # Construct them directly. Only temporary results enter the proxy pool.
    class LocalProxy < ValueProxy
      attr_reader :name

      def initialize(name, value, width, context)
        super(value, width, context)
        @name = name
      end

      # Ruby calls coerce for expressions with an integer on the left.
      def coerce(other)
        raise TypeError, "#{self.class} can't be coerced with #{other.class}" unless other.is_a?(Integer)

        width = other.zero? ? 1 : [other.bit_length, @width].max
        [LocalProxy.new(nil, other, width, @context), self]
      end

      private

      def slice_result(index, value, width)
        return super unless @name

        LocalProxy.new("#{@name}[#{index}]", value, width, @context)
      end
    end

    # Proxy for Vec access in behavior blocks (simulation mode)
    class VecProxy
      attr_reader :vec_inst, :context

      def initialize(vec_inst, context)
        @vec_inst = vec_inst
        @context = context
      end

      # Access element by index (constant or hardware)
      def [](index)
        resolved_idx = resolve_value(index)
        clamped_idx = resolved_idx.clamp(0, @vec_inst.count - 1)
        wire = @vec_inst.elements[clamped_idx]
        SignalProxy.new("#{@vec_inst.name}[#{clamped_idx}]", wire, :internal, @context)
      end

      # Set element at constant index
      def []=(index, value)
        resolved_idx = resolve_value(index)
        clamped_idx = resolved_idx.clamp(0, @vec_inst.count - 1)
        wire = @vec_inst.elements[clamped_idx]
        val = resolve_value(value)
        @context.record_assignment(wire, val)
      end

      # Iterate over elements
      def each(&block)
        @vec_inst.elements.each_with_index do |wire, i|
          proxy = SignalProxy.new("#{@vec_inst.name}[#{i}]", wire, :internal, @context)
          block.call(proxy)
        end
      end

      def each_with_index(&block)
        @vec_inst.elements.each_with_index do |wire, i|
          proxy = SignalProxy.new("#{@vec_inst.name}[#{i}]", wire, :internal, @context)
          block.call(proxy, i)
        end
      end

      # Get count of elements
      def count
        @vec_inst.count
      end

      def length
        @vec_inst.count
      end

      # Get width of each element
      def element_width
        @vec_inst.element_width
      end

      private

      def resolve_value(val)
        case val
        when Integer
          val
        when SignalProxy, OutputProxy, LocalProxy
          val.value
        else
          val.respond_to?(:value) ? val.value : val.to_i
        end
      end
    end

    # Proxy for Bundle access in behavior blocks (simulation mode)
    class BundleProxy
      attr_reader :bundle_inst, :context

      def initialize(bundle_inst, context)
        @bundle_inst = bundle_inst
        @context = context
      end

      # Access field by name
      def method_missing(method_name, *args, &block)
        if @bundle_inst.fields.key?(method_name)
          wire = @bundle_inst.fields[method_name]
          direction = @bundle_inst.field_direction(method_name)
          if direction == :output
            OutputProxy.new("#{@bundle_inst.name}.#{method_name}", wire, @context)
          else
            SignalProxy.new("#{@bundle_inst.name}.#{method_name}", wire, :input, @context)
          end
        else
          super
        end
      end

      def respond_to_missing?(method_name, include_private = false)
        @bundle_inst.fields.key?(method_name) || super
      end

      # Get all field values as hash
      def to_h
        @bundle_inst.fields.transform_values { |wire| @context.assigned_value(wire) }
      end

      # Check if field exists
      def field?(name)
        @bundle_inst.fields.key?(name)
      end

      # Get field direction
      def field_direction(name)
        @bundle_inst.field_direction(name)
      end
    end
  end
end
