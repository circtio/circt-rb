# frozen_string_literal: true

module CIRCT
  module Typed
    module Types
      def bit_set(*terms, width: nil) = BitSet.new(terms, width: width)
    end

    class BitPattern
      def to_set = BitSet.new([self])
      def union(other) = to_set.union(other)
      def subtract(other) = to_set.subtract(other)
      def ~ = ~to_set
      alias | union
      alias - subtract
    end

    # A set of bit patterns, kept as masked terms even for very large
    # address ranges. '?' discards a comparison bit at elaboration time.
    class BitSet
      attr_reader :terms, :width

      def initialize(patterns, width: nil)
        @terms = patterns.flat_map do |term|
          case term
          when Range then interval(term, width)
          when BitPattern then term
          when BitSet then term.terms
          else BitPattern.new(term)
          end
        end.uniq.freeze
        @width = width || @terms.first&.width
        raise Error, 'Expected a positive bit set width' unless @width.is_a?(Integer) && @width.positive?
        raise Error, 'Mismatched bit pattern widths' unless @terms.all? { |term| term.width == @width }
        freeze
      end

      def empty? = terms.empty?
      def to_set = self

      def matches?(value)
        return terms.any? { |t| t.matches?(value) } unless value.is_a?(Value)
        raise Error, 'Mismatched bit set input width' unless value.width == width
        return value.owner.lit(false) if empty?
        value.owner.balanced_reduce(terms.map { |t| t.matches?(value) }, &:|)
      end

      def union(other) = BitSet.new(terms + checked(other), width: width)

      def intersect(other)
        products = terms.product(checked(other)).filter_map { |a, b| a.intersect(b) }
        BitSet.new(products, width: width)
      end

      def subtract(other)
        result = checked(other).reduce(terms) do |remaining, remove|
          remaining.flat_map { |term| difference(term, remove) }
        end
        BitSet.new(result, width: width)
      end

      def ~ = BitPattern.new('?' * width) - self
      def overlaps?(other) = !intersect(other).empty?
      def covers?(other) = other.to_set.subtract(self).empty?
      alias | union
      alias & intersect
      alias - subtract

      private

      def checked(other)
        unless (other.is_a?(BitPattern) || other.is_a?(BitSet)) && other.width == width
          raise Error, 'Mismatched bit set widths'
        end
        other.to_set.terms
      end

      # Partition [low, high) into aligned power-of-two blocks.
      def interval(range, width)
        low, last = range.begin, range.end
        unless width.is_a?(Integer) && width.positive? && low.is_a?(Integer) && last.is_a?(Integer)
          raise Error, 'Specify a width and a bounded integer address range'
        end
        high = range.exclude_end? ? last : last + 1
        raise Error, 'Invalid address range' unless low >= 0 && low <= high && high <= (1 << width)
        terms = []
        while low < high
          bits = (high - low).bit_length - 1
          bits = [bits, (low & -low).bit_length - 1].min unless low.zero?
          prefix = low.to_s(2).rjust(width, '0')[0, width - bits]
          terms << BitPattern.new(prefix + '?' * bits)
          low += 1 << bits
        end
        terms
      end

      # Split only on previously unconstrained bits. After each split one
      # half is disjoint, and the other half needs the remaining tests.
      def difference(term, remove)
        return [term] unless term.overlaps?(remove)
        prefix = term.pattern.dup
        result = []
        remove.pattern.each_char.with_index do |bit, index|
          next if bit == '?' || prefix[index] != '?'
          prefix[index] = bit == '1' ? '0' : '1'
          result << BitPattern.new(prefix)
          prefix[index] = bit
        end
        result
      end
    end

    class Definition
      def list_lookup(key, defaults, table)
        rows = table.map do |label, row|
          raise Error, 'Invalid lookup row width' unless row.size == defaults.size
          [label.respond_to?(:matches?) ? label.matches?(key) : key == label, row]
        end
        defaults.each_with_index.map { |value, i| mux_case(value, rows.map { |test, row| [test, row.fetch(i)] }) }
      end

      # Each input match enables every asserted bit of its output pattern.
      # Multiple matches combine by OR. The final inverter mask is optional.
      def pla(input, terms, invert: nil)
        raise Error, 'An empty PLA has no output width' if terms.empty?
        rows = terms.map do |pattern, output|
          test = pattern.respond_to?(:matches?) ? pattern : bit_pat(pattern)
          product = output.is_a?(BitPattern) ? output : bit_pat(output)
          [test.matches?(owned(input)), product]
        end
        width = rows.first.last.width
        raise Error, 'Mismatched PLA outputs' unless rows.all? { |_, p| p.width == width }
        products = rows.map { |enable, p| mux(enable, lit(p.value, width: width), 0) }
        result = balanced_reduce(products, &:|)
        return result unless invert
        invert = bit_pat(invert) unless invert.is_a?(BitPattern)
        raise Error, 'Invalid PLA inverter mask' unless invert.width == width || invert.value.zero?
        result ^ invert.value
      end

      def sparse_vec(size, entries, default: nil, out_of_bounds: :default)
        SparseVector.new(self, size, entries, default, out_of_bounds)
      end
    end

    class SparseVector
      attr_reader :size, :cells, :type

      def initialize(owner, size, entries, default, out_of_bounds)
        raise Error, 'Expected a positive sparse vector size' unless size.is_a?(Integer) && size.positive?
        raise Error, 'Invalid sparse vector bound behavior' unless %i[first default undefined].include?(out_of_bounds)
        @owner, @size, @bounds = owner, size, out_of_bounds
        @cells = {}
        entries.each do |index, value|
          unless index.is_a?(Integer) && index.between?(0, size - 1) && !cells.key?(index)
            raise Error, "Invalid or repeated sparse index #{index}"
          end
          cells[index] = owner.coerce_value(value)
        end
        @cells.freeze
        @default = owner.coerce_value(default, cells.values.first&.type) unless default.nil?
        types = [*cells.values, @default].compact.map(&:type)
        raise Error, 'An empty sparse vector needs a default' if types.empty?
        @type = types.reduce { |a, b| owner.common_type(a, b) }.passive
        raise Error, 'Specify index 0 for first-element fallback' if @bounds == :first && !cells.key?(0)
      end

      def read(index, lookup: :binary)
        addr = @owner.coerce_value(index)
        raise Error, 'Expected unsigned sparse vector address' unless %i[uint bool].include?(addr.type.kind)
        unless %i[binary one_hot if_else].include?(lookup)
          raise Error, "Unknown sparse lookup #{lookup}"
        end
        fallback = @default || undefined
        if @bounds != :default && (1 << addr.width) > size
          beyond = @bounds == :first ? cells.fetch(0) : undefined
          fallback = @owner.mux(addr >= size, beyond, fallback)
        end
        options = cells.map { |k, v| [addr == k, v] }
        result = if cells.empty?
                   fallback
                 elsif lookup == :binary
                   dense = @owner.vec_init(fallback, *cells.values)
                   code = @owner.mux_lookup(addr, 0, cells.keys.each_with_index.map { |k, i| [k, i + 1] })
                   dense[code]
                 elsif lookup == :one_hot
                   none = !@owner.balanced_reduce(options.map(&:first), &:|)
                   @owner.mux_1h(options + [[none, fallback]])
                 else
                   @owner.mux_case(fallback, options)
                 end
        result.named(@owner.unique('sparse'))
      end
      alias [] read

      private

      def undefined
        value = @owner.wire(@owner.unique('unused'), type)
        value.invalidate
        value
      end
    end
  end
end
