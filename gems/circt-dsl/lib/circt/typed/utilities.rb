# frozen_string_literal: true

module CIRCT
  module Typed
    # Elaboration-time helpers. These accept Ruby integers, never hardware
    # values. The *_up and *_down variants always allocate at least one bit.
    module Types
      def log2_ceil(n)
        raise Error, 'Expected a positive size' unless n.is_a?(Integer) && n.positive?
        (n - 1).bit_length
      end

      def log2_floor(n)
        raise Error, 'Expected a positive size' unless n.is_a?(Integer) && n.positive?
        n.bit_length - 1
      end

      def log2_up(n) = n == 0 ? 1 : [1, log2_ceil(n)].max
      def log2_down(n) = [1, log2_floor(n)].max
      def power_of_two?(n) = n.positive? && (n & (n - 1)).zero?
      def unsigned_bit_length(n) = n.negative? ? raise(Error, 'Negative unsigned literal') : n.bit_length
      def signed_bit_length(n) = n.zero? ? 0 : n.bit_length + 1
      def bit_pat(pattern) = BitPattern.new(pattern)
    end

    # '?' is a masked comparison bit. It is never a four-state literal.
    class BitPattern
      attr_reader :mask, :value, :width, :pattern

      def initialize(text)
        @pattern = text.to_s.delete('_ ').delete_prefix('b')
        raise Error, "Invalid bit pattern #{text.inspect}" unless @pattern.match?(/\A[01?]+\z/)
        @width = @pattern.length
        @mask = @pattern.tr('01?', '110').to_i(2)
        @value = @pattern.tr('?', '0').to_i(2)
        @pattern.freeze
        freeze
      end

      def matches?(other)
        if other.is_a?(Value)
          raise Error, 'Pattern and operand must be the same width' unless other.width == width
          (other.as_uint & mask) == value
        else
          other.is_a?(Integer) && other.between?(0, (1 << width) - 1) && (other & mask) == value
        end
      end

      def overlaps?(other)
        width == other.width && ((value ^ other.value) & mask & other.mask).zero?
      end

      def covers?(other) = overlaps?(other) && (other.mask & mask) == mask

      def intersect(other)
        return unless overlaps?(other)
        BitPattern.new(pattern.chars.zip(other.pattern.chars).map { |x, y| x == '?' ? y : x }.join)
      end

      def cat(other) = BitPattern.new(pattern + other.pattern)
      def [](hi, lo = hi)
        raise Error, 'Invalid pattern slice' unless 0 <= lo && lo <= hi && hi < width
        BitPattern.new(pattern[width - hi - 1, hi - lo + 1])
      end

      def eql?(other) = other.is_a?(BitPattern) && pattern == other.pattern
      alias == eql?
      def hash = pattern.hash
      def to_s = "b#{pattern}"
    end

    class Definition
      def vec_tabulate(*dimensions, &block)
        unless block && !dimensions.empty? && dimensions.all? { |n| n.is_a?(Integer) && n.positive? }
          raise Error, 'Expected positive dimensions and a vector generator'
        end
        generate = lambda do |indices|
          return block.call(*indices) if indices.size == dimensions.size
          vec_init(*Array.new(dimensions.fetch(indices.size)) { |i| generate.call(indices + [i]) })
        end
        generate.call([])
      end

      def vec_fill(*dimensions, &block)
        raise Error, 'Expected a vector generator' unless block
        vec_tabulate(*dimensions) { block.call }
      end

      def vec_iterate(first, length, &block)
        raise Error, 'Expected a positive length and a next-value function' unless block && length.is_a?(Integer) && length.positive?
        values = [coerce_value(first)]
        (length - 1).times { values << block.call(values.last) }
        vec_init(*values)
      end

      def vec_init(*values)
        list = values.flatten.map { |v| coerce_value(v) }
        raise Error, 'VecInit requires at least one value' if list.empty?
        ty = list.map(&:type).reduce { |a, b| common_type(a, b) }
        lit(list, type: vec(list.size, ty))
      end

      def mixed_vec_init(*values)
        list = values.flatten.map { |v| coerce_value(v) }
        lit(list, type: mixed_vec(*list.map(&:type)))
      end

      def common_type(a, b)
        check_types(a, b)
        return a.with(element: common_type(a.element, b.element)) if a.element
        return a.with(fields: a.fields.to_h { |k, t| [k, common_type(t, b[k])] }) if a.fields
        width = [a.width, b.width].max if a.width && b.width
        return uint(width) if a.kind != b.kind && a.integer? && b.integer?
        a.with(width: width)
      end

      def wire_default(name, value, type: nil)
        default = coerce_value(value, type)
        wire(name, type || default.type.passive, default: default)
      end

      def reg_next(value, init: nil, name: unique('delay'), **options)
        reg_enable(value, lit(true), name: name, init: init, **options)
      end

      def reg_enable(value, enable, init: nil, name: unique('enabled'), **options)
        value = owned(value)
        r = reg(name, value.type.passive, init: init, **options)
        when_(coerce_value(enable, bool)) { r <= value }
        r
      end

      def shift_registers(value, cycles, enable: true, init: nil, name: unique('shift'), **options)
        raise Error, 'Expected a non-negative delay' unless cycles.is_a?(Integer) && cycles >= 0
        Array.new(cycles) do |i|
          value = reg_enable(value, enable, init: init, name: :"#{name}_#{i}", **options)
        end
      end

      def shift_register(value, cycles, **options) = shift_registers(value, cycles, **options).last || value

      def fill(n, value)
        raise Error, 'Expected a non-negative repeat count' unless n.is_a?(Integer) && n >= 0
        cat(*Array.new(n, value))
      end

      def fill_interleaved(n, value) = cat(*bools(value).reverse.map { |bit| fill(n, bit) })
      def and_each(enable, value)
        mux(enable, owned(value), lit(0).as_type_of(value))
      end

      def scan_left_or(value) = scan_or(value, :left)
      def scan_right_or(value) = scan_or(value, :right)

      def scan_or(value, direction)
        width = owned(value).type.width
        unless %i[uint bool].include?(value.type.kind) && width&.positive?
          raise Error, 'Bit scans require a sized unsigned integer'
        end
        distance = 1
        while distance < width
          shifted = direction == :left ? (value << distance).take(width) : (value >> distance)
          value |= shifted
          distance *= 2
        end
        value
      end
      private :scan_or

      def reverse(value) = cat(*bools(value))
      def binary_to_gray(value) = value ^ (value >> 1)

      def gray_to_binary(value)
        shift = 1
        while shift < value.width
          value ^= value >> shift
          shift *= 2
        end
        value
      end

      def bools(value)
        return value.map { |v| coerce_value(v, bool).as_bool } if value.is_a?(Array)
        return value.to_a.map(&:as_bool) if value.type.aggregate?
        value.as_bools
      end

      def pop_count(value)
        bits = bools(value)
        return lit(0, width: 0) if bits.empty?
        balanced_reduce(bits.map(&:as_uint)) { |a, b| a.add_full(b) }.resize(bits.length.bit_length)
      end

      def pop_count_at_least(n, value) = n <= 0 ? lit(true) : pop_count(value) >= n
      def pop_count_greater_than(n, value) = pop_count_at_least(n + 1, value)
      def pop_count_equal(n, value) = n.negative? ? lit(false) : pop_count(value) == n

      def balanced_reduce(values, &block)
        raise Error, 'Empty hardware reduction' if values.empty?
        while values.length > 1
          values = values.each_slice(2).map { |a, b| b ? block.call(a, b) : a }
        end
        values.first
      end

      def uint_to_oh(index, width = nil)
        width ||= 1 << owned(index).width
        raise Error, 'Invalid one-hot width' unless width.between?(0, Type::MAX_WIDTH)
        return lit(width, width: width) if width <= 1
        lit(1).shift_left_full(index.resize(log2_ceil(width))).resize(width)
      end

      def oh_to_uint(value)
        bits = bools(value)
        return lit(0) if bits.size <= 1
        cat(*log2_ceil(bits.size).times.to_a.reverse.map do |i|
          bits.select.with_index { |_, k| k[i] == 1 }.reduce(:|)
        end)
      end

      def priority_encoder(value)
        bits = bools(value)
        return lit(0) if bits.length <= 1
        priority_mux(bits.zip(bits.each_index.map { |i| lit(i, width: log2_ceil(bits.size)) }))
      end

      def priority_encoder_oh(value)
        bits = bools(value)
        return lit(0, width: 0) if bits.empty?
        word = cat(*bits.reverse)
        word & (lit(0, width: bits.size) - word)
      end

      def log2(value)
        bits = bools(value)
        return lit(0) if bits.size <= 1
        priority_mux(bits.each_with_index.map { |b, i| [b, lit(i, width: log2_ceil(bits.size))] }.reverse)
      end

      def mux_case(fallback, pairs)
        pairs.to_a.reverse_each.reduce(coerce_value(fallback)) { |v, (cond, data)| mux(cond, data, v) }
      end

      def mux_lookup(key, fallback, pairs)
        mux_case(fallback, pairs.map { |label, data| [label.respond_to?(:matches?) ? label.matches?(key) : key == label, data] })
      end

      def priority_mux(pairs, values = nil)
        pairs = bools(pairs).zip(values) if values
        raise Error, 'Empty priority multiplexer' if pairs.empty?
        mux_case(pairs.last.last, pairs[0...-1])
      end

      def mux_1h(pairs, values = nil)
        pairs = bools(pairs).zip(values) if values
        raise Error, 'Empty one-hot multiplexer' if pairs.empty?
        items = pairs.map { |c, v| [coerce_value(c, bool), coerce_value(v)] }
        ty = items.map { |_, v| v.type }.reduce { |a, b| common_type(a, b) }.passive
        masked = items.map do |cond, value|
          sized = wire_default(unique('choice'), value, type: ty)
          mux(cond, sized.as_uint, lit(0, width: ty.width))
        end
        balanced_reduce(masked, &:|).as_type_of(ty)
      end

      # Reduce three rows into sum and carry without a carry chain. Only
      # the last two rows require a carry-propagating adder.
      def carry_save_add(*terms, bits: []) = sum_carry(*terms, bits: bits).reduce(:+)

      def sum_carry(*terms, bits: [])
        rows = terms.flatten.map { |x| coerce_value(x) }
        rows.concat(bits.map { |bit| coerce_value(bit, bool).as_bool })
        return [lit(0, width: 0), lit(0, width: 0)] if rows.empty?
        raise Error, 'Expected unsigned terms' if rows.any? { |row| !%i[uint bool].include?(row.type.kind) }
        width = rows.sum { |x| (1 << x.width) - 1 }.bit_length
        rows.map! { |x| x.as_uint.pad(width) }
        while rows.size > 2
          rows = rows.each_slice(3).flat_map do |group|
            next group if group.size != 3
            a, b, c = group
            carry = (a & b) | (b & c) | (a & c)
            [a ^ b ^ c, carry.shift_left_full(1).resize(width)]
          end
        end
        rows << lit(0, width: 0) if rows.size == 1
        rows
      end
    end

    class Value
      def literal? = owner.items.fetch(id)[:op] == :literal
      def literal_value = literal? ? Integer(owner.items.fetch(id)[:value], 10) : nil

      def extract(index) = self[index]
      def take(n) = n == 0 ? owner.lit(0, width: 0) : bits(n - 1, 0)
      def implies(other) = !as_bool | owner.coerce_value(other, bool).as_bool
      def bit_set(index, enabled)
        raise Error, 'bit_set requires unsigned data' unless %i[bool uint].include?(type.kind)
        bit = owner.lit(1, width: 1).shift_left_full(index)
        owner.mux(owner.coerce_value(enabled, bool), self | bit, ~(~self | bit))
      end

      def as_bools = Array.new(width) { |i| self[i] }
      def map(&block) = each.map(&block)
      def zip(*others) = to_a.zip(*others.map(&:to_a))
      def reduce_tree(&block) = owner.balanced_reduce(to_a, &block)
      def forall(&block) = map(&block).reduce(:&) || owner.lit(true)
      def exists(&block) = map(&block).reduce(:|) || owner.lit(false)
      def contains(value) = exists { |v| v == value }
      def count(&block)
        return type.length if !block && type.kind == :vec
        return self[:count] if !block && type.fields&.key?(:count)
        owner.pop_count(map(&block))
      end
      def index_where(&block) = owner.priority_encoder(map(&block))
      def only_index_where(&block) = owner.oh_to_uint(map(&block))
      def last_index_where(&block)
        owner.priority_mux(map(&block).each_with_index.map { |v, i| [v, i] }.reverse)
      end

      def rotate_left(by)
        return self if width <= 1
        if by.is_a?(Value)
          return by.as_bools.each_with_index.reduce(self) { |v, (test, i)| owner.mux(test, v.rotate_left((1 << i) % width), v) }
        end
        n = by % width
        n.zero? ? self : owner.cat(tail(n), head(n))
      end

      def rotate_right(by)
        return rotate_left(-by) if by.is_a?(Integer)
        by.as_bools.each_with_index.reduce(self) { |v, (test, i)| owner.mux(test, v.rotate_right((1 << i) % width), v) }
      end
    end
  end
end
