# frozen_string_literal: true

require_relative '../bit_range'

module RHDL
  module DSL
    # Bit slice expression
    class BitSlice
      attr_reader :signal, :range

      def initialize(signal, range)
        @signal = signal
        @range = BitRange.normalize(range)
      end

      def to_verilog
        low, high = [range.begin, range.end].minmax
        "#{signal.to_verilog}[#{high}:#{low}]"
      end
    end
  end
end
