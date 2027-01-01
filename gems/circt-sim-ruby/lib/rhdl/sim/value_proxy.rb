# frozen_string_literal: true

require 'rhdl/dsl/bit_range'
require 'rhdl/dsl/branching'
require_relative 'signed'

module RHDL
  module Sim
    # Wire operands and intermediate expressions use the same widths as
    # the synthesis DSL, including the extra carry bit of an addition.
    module BinaryOperations
      # Bitwise operators
      def &(other)
        width = result_width(other)
        ValueProxy.create(compute_masked(:&, other, width), width, @context)
      end

      def |(other)
        width = result_width(other)
        ValueProxy.create(compute_masked(:|, other, width), width, @context)
      end

      def ^(other)
        width = result_width(other)
        ValueProxy.create(compute_masked(:^, other, width), width, @context)
      end

      def ~
        ValueProxy.create((~value) & MaskCache.mask(@width), @width, @context)
      end

      # Arithmetic operators
      def +(other)
        ValueProxy.create(compute(:+, other), result_width(other) + 1, @context)
      end

      def -(other)
        # An underflow wraps at the operand width before any later widening.
        width = result_width(other)
        ValueProxy.create(compute_masked(:-, other, width), width, @context)
      end

      def *(other)
        ValueProxy.create(compute(:*, other), @width + operand_width(other), @context)
      end

      def when_true(condition)
        ConditionalProxy.new(self, condition, @context)
      end

      private

      def operand_width(other)
        return other.width if other.respond_to?(:width)
        return [other.bit_length, 1].max if other.is_a?(Integer)

        1
      end

      def result_width(other)
        [@width, operand_width(other)].max
      end
    end

    # Proxy for intermediate computed values in simulation behavior blocks
    # Allows operator chaining while tracking width
    class ValueProxy
      include Signed
      include BinaryOperations

      attr_reader :width

      def initialize(value, width, context)
        @value = value
        @width = width
        @context = context
      end

      # Reinitialize for pooling - avoids allocation
      def reinitialize(value, width, context)
        @value = value
        @width = width
        @context = context
        self
      end

      def value
        @value
      end

      # Create a new proxy, using pool if available
      def self.create(value, width, context)
        if context.respond_to?(:proxy_pool) && (pool = context.proxy_pool)
          pool.acquire(value, width, context)
        else
          new(value, width, context)
        end
      end

      def /(other)
        other_val = resolve(other)
        result = other_val != 0 ? @value / other_val : 0
        ValueProxy.create(result, @width, @context)
      end

      def %(other)
        other_val = resolve(other)
        result = other_val != 0 ? @value % other_val : 0
        ValueProxy.create(result, @width, @context)
      end

      # Shift operators
      def <<(amount)
        ValueProxy.create((@value << resolve(amount)) & MaskCache.mask(@width), @width, @context)
      end

      def >>(amount)
        ValueProxy.create(@value >> resolve(amount), @width, @context)
      end

      # Comparison operators
      def ==(other)
        ValueProxy.create((@value == resolve(other)) ? 1 : 0, 1, @context)
      end

      def !=(other)
        ValueProxy.create((@value != resolve(other)) ? 1 : 0, 1, @context)
      end

      def <(other)
        ValueProxy.create((@value < resolve(other)) ? 1 : 0, 1, @context)
      end

      def >(other)
        ValueProxy.create((@value > resolve(other)) ? 1 : 0, 1, @context)
      end

      def <=(other)
        ValueProxy.create((@value <= resolve(other)) ? 1 : 0, 1, @context)
      end

      def >=(other)
        ValueProxy.create((@value >= resolve(other)) ? 1 : 0, 1, @context)
      end

      # Keep comparisons available when an output overrides <= for assignment.
      alias_method :ule, :<=
      alias_method :uge, :>=

      # Bit selection
      def [](index)
        if index.is_a?(Range)
          index = RHDL::DSL::BitRange.normalize(index)
          low, high = [index.begin, index.end].minmax
          slice_width = high - low + 1
          slice_result(index, (@value >> low) & MaskCache.mask(slice_width), slice_width)
        else
          bit = resolve(index)
          slice_result(bit, (@value >> bit) & 1, 1)
        end
      end

      # Concatenation
      def concat(*others)
        result = @value & MaskCache.mask(@width)
        total_width = @width
        others.each do |other|
          other_val = resolve(other)
          other_width = other.respond_to?(:width) ? other.width : (other_val == 0 ? 1 : other_val.bit_length)
          result = (result << other_width) | (other_val & MaskCache.mask(other_width))
          total_width += other_width
        end
        ValueProxy.create(result, total_width, @context)
      end

      # Replication
      def replicate(times)
        result = 0
        times.times do |i|
          result |= (@value << (i * @width))
        end
        ValueProxy.create(result, @width * times, @context)
      end

      def to_i
        @value
      end

      # Coercion support
      def coerce(other)
        [ValueProxy.create(other, other == 0 ? 1 : other.bit_length, @context), self]
      end

      private

      def slice_result(_index, value, width)
        ValueProxy.create(value, width, @context)
      end

      def compute(op, other)
        other_val = resolve(other)
        @value.send(op, other_val)
        # Don't mask here - let the caller specify the width for masking
      end

      def compute_masked(op, other, width)
        other_val = resolve(other)
        result = @value.send(op, other_val)
        result & MaskCache.mask(width)
      end

      def resolve(other)
        case other
        when SignalProxy, OutputProxy, ValueProxy
          other.value
        when Integer
          other
        when TrueClass
          1
        when FalseClass
          0
        else
          other.respond_to?(:value) ? other.value : other.to_i
        end
      end
    end

    # A conditional is a value even without an explicit fallback. Keep it
    # outside the temporary pool because otherwise can still widen it.
    class ConditionalProxy < ValueProxy
      def initialize(signal, condition, context)
        @selected = resolve(condition) != 0
        super(@selected ? signal.value : 0, signal.width, context)
      end

      def otherwise(value)
        @width = [@width, DSL::Branching.width(value)].max
        unless @selected
          source_width = value.is_a?(Integer) ? @width : operand_width(value)
          @value = resolve(value) & MaskCache.mask(source_width)
        end
        self
      end
    end
  end
end
