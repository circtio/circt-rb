# frozen_string_literal: true

module CIRCT
  # A hardware type is immutable. Symbols and lambdas in a generator's public
  # declaration are evaluated once for each specialization.
  module Typed
    class Error < ArgumentError; end
    class Unsupported < Error; end
    class UnknownValue < Error; end

    class Type
      MAX_WIDTH = (1 << 24) - 1
      attr_reader :kind, :length, :element, :fields, :codes, :layer

      def initialize(kind, width: nil, length: nil, element: nil, fields: nil, flip: false, codes: nil, layer: nil, const: false)
        @kind, @bits, @length, @element, @flip = kind, width, length, element, flip
        @layer, @const = layer, const
        @fields = fields&.transform_keys(&:to_sym)&.freeze
        @codes = codes&.freeze
        if @bits.is_a?(Integer) && !@bits.between?(kind == :uint ? 0 : 1, MAX_WIDTH)
          raise Error, "Invalid #{kind} width #{@bits}"
        end
        raise Error, 'Vector length cannot be negative' if length.is_a?(Integer) && length.negative?
        raise Error, 'Expected typed vector element' if kind == :vec && !element.is_a?(Type)
        if @fields && !@fields.all? { |name, type| name.to_s.match?(/\A[a-zA-Z_][\w$]*\z/) && type.is_a?(Type) }
          raise Error, 'Bundle fields need names and hardware types'
        end

        freeze
      end

      def width
        return element.width if probe?
        return @length * @element.width if @kind == :vec && @length.is_a?(Integer) && @element.width
        return fields.values.sum(&:width) if fields && fields.values.all?(&:width)

        @bits if @bits.is_a?(Integer)
      end

      def probe? = %i[probe rw_probe].include?(kind)
      def const? = @const
      def signed? = kind == :sint
      def flipped? = @flip
      def aggregate? = !@fields.nil? || @kind == :vec
      def integer? = %i[uint sint bool enum].include?(kind)
      def reset? = %i[reset async_reset bool].include?(kind)

      def with(width: @bits, flip: @flip, length: @length, element: @element, fields: @fields, const: @const)
        if width == @bits && flip == @flip && length == @length && element.equal?(@element) &&
           fields.equal?(@fields) && const == @const
          return self
        end
        Type.new(kind, width: width, flip: flip, length: length, element: element, fields: fields, codes: codes, layer: layer, const: const)
      end

      def flipped = with(flip: !flipped?)
      def passive
        with(flip: false, element: element&.passive, fields: fields&.transform_values(&:passive))
      end

      def resolve(context)
        return self if !element && !fields && (@bits.is_a?(Integer) || @bits.nil?)
        dimension = lambda do |expr|
          case expr
          when Symbol then context.param(expr)
          when Proc then context.instance_exec(&expr)
          else expr
          end
        end
        w = dimension.call(@bits)
        n = dimension.call(length)
        raise Error, "Invalid width #{w.inspect}" unless w.nil? || w.is_a?(Integer)
        raise Error, "Invalid vector length #{n.inspect}" if kind == :vec && !n.is_a?(Integer)

        with(width: w, length: n, element: element&.resolve(context), fields: fields&.transform_values { |t| t.resolve(context) })
      end

      def member_key(key)
        if kind == :vec
          return key if key.is_a?(Value)
          raise Error, "Index #{key} outside Vec(#{length})" unless key.is_a?(Integer) && key.between?(0, length - 1)
          return key
        end
        name = if kind == :mixed_vec && key.is_a?(Integer)
                 :"_#{key}"
               elsif key.respond_to?(:to_sym)
                 key.to_sym
               end
        raise Error, "No field #{key} on #{kind}" unless fields&.key?(name)
        name
      end

      def [](*path)
        path.reduce(self) do |type, key|
          member = type.member_key(key)
          type.kind == :vec ? type.element : type.fields.fetch(member)
        end
      end

      def canonical_path(path)
        current = self
        path.map do |key|
          member = current.member_key(key)
          current = current.kind == :vec ? current.element : current.fields.fetch(member)
          member
        end
      end

      def keys
        return 0...length if kind == :vec
        return fields.keys if fields

        raise Error, "Expected aggregate, got #{kind}"
      end

      def each_leaf(path = [], reverse = false, &block)
        return enum_for(:each_leaf, path, reverse) unless block
        reverse ^= flipped?
        if aggregate?
          keys.each { |k| self[k].each_leaf(path + [k], reverse, &block) }
        else
          block.call(path, self, reverse)
        end
      end

      def wire_type
        return {kind: :const, element: with(const: false).wire_type} if const?
        return {kind: :probe, element: element.wire_type, writable: kind == :rw_probe, layer: layer}.compact if probe?
        case kind
        when :bundle, :mixed_vec
          { kind: :bundle, fields: fields.map { |k, t| { name: k, flip: t.flipped?, type: t.wire_type } } }
        when :vec then { kind: :vec, length: length, element: element.wire_type }
        when :enum, :uint, :sint, :analog then { kind: kind == :enum ? :uint : kind, width: width }.compact
        else { kind: kind }
        end
      end

      def code(value)
        if value.is_a?(Integer)
          raise Error, "Invalid enum encoding #{value}" if codes && !codes.value?(value)
          return value
        end
        return value ? 1 : 0 if kind == :bool && (value.equal?(true) || value.equal?(false))
        return codes.fetch(value) { raise Error, "Invalid enum value #{value.inspect}" } if codes

        raise Error, "Expected #{kind} integer, got #{value.inspect}"
      end

      def check(value)
        value = code(value)
        bits = width || raise(Error, "Unresolved #{kind} width")
        limit = 1 << (signed? ? bits - 1 : bits)
        unless value.between?(signed? ? -limit : 0, limit - 1)
          raise Error, "#{value} does not fit #{kind}(#{bits})"
        end
        value
      end

      # Ruby uses arbitrary precision integers. Truncate and sign-extend
      # after each operation, before passing the result to another operation.
      def cast(value)
        return if value.nil?
        bits = width || raise(Error, "Unresolved #{kind} width")
        mask = (1 << bits) - 1
        value &= mask
        signed? && value[bits - 1] == 1 ? value - mask - 1 : value
      end

      def compatible?(other)
        return other.reset? if kind == :reset
        return reset? if other.kind == :reset
        return %i[uint bool].include?(other.kind) if %i[uint bool].include?(kind)
        return false unless kind == other.kind
        return length == other.length && element.compatible?(other.element) if kind == :vec
        return fields.keys == other.fields.keys && fields.all? { |k, t| t.compatible?(other[k]) } if fields
        return codes.equal?(other.codes) if codes

        true
      end

      def inspect
        return "enum(#{codes})" if codes
        return "#{kind}(#{fields.inspect})" if fields
        return "vec(#{length}, #{element.inspect})" if element

        @bits ? "#{kind}(#{@bits})" : kind.to_s
      end
    end

    module Types
      def uint(width = nil) = Type.new(:uint, width: width)
      def sint(width = nil) = Type.new(:sint, width: width)
      def bool = Type.new(:bool, width: 1)
      def clock_type = Type.new(:clock, width: 1)
      def reset_type = Type.new(:reset, width: 1)
      def async_reset = Type.new(:async_reset, width: 1)
      def const(type) = type.with(const: true)
      def probe_type(type, writable: false, layer: nil)
        Type.new(writable ? :rw_probe : :probe, element: type.passive, layer: layer)
      end
      def analog(width = 1) = Type.new(:analog, width: width)
      def flipped(type) = type.flipped
      def bundle(**fields) = Type.new(:bundle, fields: fields)
      def vec(length, element)
        # A vector's elements always share a single orientation.
        Type.new(:vec, length: length, element: element.with(flip: false), flip: element.flipped?)
      end
      def valid_io(element) = bundle(valid: bool, bits: element)
      def decoupled(element) = bundle(ready: flipped(bool), valid: bool, bits: element)
      def irrevocable(element) = decoupled(element)
      def enq_io(element) = decoupled(element)
      def deq_io(element) = flipped(decoupled(element))
      def mixed_vec(*types)
        Type.new(:mixed_vec, fields: types.flatten.each_with_index.to_h { |t, i| [:"_#{i}", t] })
      end

      def enum(*names, **mapping)
        raise Error, 'Use either names or explicit encodings' unless names.empty? || mapping.empty?
        entries = names.empty? ? mapping : names.each_with_index.to_h
        if entries.empty? || (!names.empty? && names.uniq != names) ||
           entries.values.uniq.size != entries.size || !entries.values.all? { |i| i.is_a?(Integer) && i >= 0 }
          raise Error, 'An enum needs distinct names and non-negative encodings'
        end
        Type.new(:enum, width: [entries.values.max.bit_length, 1].max, codes: entries)
      end
    end
    extend Types
  end
end
