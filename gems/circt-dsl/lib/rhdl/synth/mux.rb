# frozen_string_literal: true

require 'rhdl/dsl/branching'

module RHDL
  module Synth
    # Synthesis mux (conditional)
    class Mux < Expr
      attr_reader :condition, :when_false

      def initialize(condition, when_true, when_false, width)
        @condition = condition
        @when_true = when_true
        @when_false = when_false
        super(width)
      end

      # Preserve the existing arm reader while allowing a nested conditional.
      def when_true(condition = nil)
        return @when_true if condition.nil?

        super
      end

      def otherwise(value)
        @width = [@when_true.width, DSL::Branching.width(value)].max
        @when_false = if value.is_a?(Integer) && value.negative?
          Literal.new(value & ((1 << @width) - 1), @width)
        else
          wrap(value)
        end
        self
      end

      def to_ir(cache = nil)
        memoize_ir(cache) do
          RHDL::Codegen::CIRCT::IR::Mux.new(
            condition: @condition.to_ir(cache),
            when_true: @when_true.to_ir(cache),
            when_false: @when_false.to_ir(cache),
            width: @width
          )
        end
      end
    end
  end
end
