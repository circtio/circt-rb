# frozen_string_literal: true

module RHDL
  module DSL
    # Signed CIRCT operations use fixed-width two's complement operands.
    # Their results are bit vectors just like the ordinary DSL operators.
    module Signed
      PREDICATES = { slt: :<, sle: :<=, sgt: :>, sge: :>= }.freeze
      METHODS = { shrs: :'>>>', divs: :divs, mods: :mods, slt: :slt, sle: :sle, sgt: :sgt, sge: :sge }.freeze
      OPS = METHODS.values.freeze

      METHODS.each do |name, op|
        define_method(name) do |other|
          signed_binary(op, other, PREDICATES.key?(op) ? 1 : width)
        end
      end

      # Explicit width conversions use the source sign bit before resizing.
      # Operate on the public vector API in both simulation and synthesis.
      def resize(bits, signed: false)
        raise ArgumentError, 'Expected a positive bit width' unless bits.is_a?(Integer) && bits.positive?
        return self if bits == width
        return self[(bits - 1)..0] if bits < width

        high = signed ? self[width - 1] : (self[0] & 0)
        high.replicate(bits - width).concat(self)
      end

      def self.evaluate(op, left, right, bits)
        modulus = 1 << bits
        sign = modulus >> 1
        lhs = ((left + sign) % modulus) - sign
        rhs = right % modulus
        return lhs >> [rhs, bits].min if op == :'>>>'

        rhs -= modulus if rhs >= sign
        predicate = PREDICATES[op]
        return lhs.public_send(predicate, rhs) ? 1 : 0 if predicate
        return nil if rhs.zero?

        # Ruby's integer division rounds down. CIRCT truncates toward zero.
        quotient = (lhs.abs / rhs.abs) * (lhs.negative? == rhs.negative? ? 1 : -1)
        op == :divs ? quotient : lhs - quotient * rhs
      end
    end
  end
end
