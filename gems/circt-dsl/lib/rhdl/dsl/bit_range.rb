# frozen_string_literal: true

module RHDL
  module DSL
    module BitRange
      # HDL ranges can run in either direction. Convert the final endpoint
      # once, before computing widths, caching expressions or reading bits.
      def self.normalize(range)
        return range unless range.exclude_end?

        first = range.begin
        last = range.end
        raise ArgumentError, "Empty bit slice #{range.inspect}" if first == last

        first..(first < last ? last - 1 : last + 1)
      end
    end
  end
end
