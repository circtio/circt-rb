# frozen_string_literal: true

module CIRCT
  module Typed
    # Handles belong to one module. No Ruby numeric operator may silently
    # compare, concatenate or resize values from different elaborations.
    class Value
      include Types
      attr_reader :owner, :id, :root, :path, :direction

      def initialize(owner, id, root: nil, path: [], direction: :source)
        @owner, @id, @root, @path, @direction = owner, id, root || id, path.freeze, direction
        freeze
      end

      def type = owner.types.fetch(id)
      def width = type.width || raise(Error, "Unresolved width of #{inspect}")
      def signed? = type.signed?
      def inspect = "#{owner.name}.#{owner.items[root][:name] || root}#{path.map { |k| "[#{k}]" }.join} (#{type.inspect})"

      def <=(rhs) = owner.connect(self, rhs)
      def connect(rhs, mode: :bulk, **options) = owner.connect(self, rhs, mode: mode, strict: true, **options)
      def invalidate = owner.invalidate(self)
      def fire = type.fields&.key?(:ready) ? self[:ready] & self[:valid] : self[:valid]

      def enqueue(data)
        owner.connect(self[:bits], data)
        owner.connect(self[:valid], true)
        self
      end

      def no_enqueue
        owner.connect(self[:valid], false)
        owner.invalidate(self[:bits])
        self
      end

      def dequeue
        owner.connect(self[:ready], true)
        self[:bits]
      end

      def no_dequeue
        owner.connect(self[:ready], false)
        self
      end
      def as_uint = owner.pack(self)
      def as_bool
        raise Error, 'as_bool requires one bit' unless width == 1
        prim(:asUInt, bool)
      end

      def as_sint = type.aggregate? ? as_uint.as_sint : prim(:asSInt, sint(width))
      def as_clock = as_bool.prim(:asClock, clock_type)
      def as_async_reset = as_bool.prim(:asAsyncReset, async_reset)
      def as_type_of(other) = owner.unpack(as_uint, other.is_a?(Value) ? other.type : other)
      def to_signed = signed? ? self : prim(:cvt, sint(width + 1))
      def named(name) = owner.local(name, self)
      def reduce_and = prim(:andr, bool)
      def reduce_or = prim(:orr, bool)
      def reduce_xor = prim(:xorr, bool)
      def ~ = reinterpret(prim(:not, uint(width)))
      def ! = width == 1 ? as_bool.prim(:not, bool) : (self == 0)
      def -@ = owner.lit(0, signed: signed?) - self
      def neg_full = prim(:neg, sint(width + 1))
      def abs = signed? ? owner.mux(self < 0, -self, self) : self

      def prim(name, result, *others, params: [], signed: false)
        owner.prim(name, result, self, *others, params: params, signed: signed)
      end

      def reinterpret(value)
        return value.as_sint if signed?
        type.kind == :bool && value.width == 1 ? value.as_bool : value
      end

      def operand(rhs)
        rhs = owner.coerce_value(rhs, type)
        unless type.integer? && rhs.type.integer? && signed? == rhs.signed? &&
               (type.kind != :enum || type.compatible?(rhs.type)) && (rhs.type.kind != :enum || rhs.type.compatible?(type))
          raise Error, "Incompatible operands #{type.inspect} and #{rhs.type.inspect}"
        end
        rhs
      end

      def coerce(other) = [owner.coerce_value(other, type), self]

      { :+ => :add_wrap, :- => :sub_wrap, add_full: :add, sub_full: :sub, :* => :mul, :/ => :div, :% => :rem,
        :& => :and, :| => :or, :^ => :xor, :< => :lt, le: :leq, :> => :gt, :>= => :geq, :== => :eq, :!= => :neq }.each do |method, op|
        define_method(method) do |rhs|
          if type.aggregate? && %i[eq neq].include?(op)
            eq = owner.aggregate_eq(self, rhs)
            return op == :eq ? eq : !eq
          end
          if op == :mul && rhs.is_a?(Value) && signed? != rhs.signed?
            # Preserve the unsigned operand's high bit, then discard the
            # redundant high sign bit from the full signed product.
            raise Error, 'Cast enum values before multiplication' unless
              [self, rhs].all? { |x| %i[uint sint bool].include?(x.type.kind) }
            return (to_signed * rhs.to_signed).tail(1).as_sint
          end
          rhs = operand(rhs)
          if %i[eq neq lt leq gt geq].include?(op)
            return prim(op, bool, rhs)
          end
          raise Error, 'Cast enum values before arithmetic' if type.kind == :enum
          max = [width, rhs.width].max
          return reinterpret(prim(op, uint(max), rhs)) if %i[and or xor].include?(op)
          w = case op
              when :add, :sub then max + 1
              when :mul then width + rhs.width
              when :div then width + (signed? ? 1 : 0)
              when :rem then [width, rhs.width].min
              else max
              end
          wrap = %i[add_wrap sub_wrap].include?(op)
          value = prim(op, signed? ? sint(w) : uint(w), rhs, signed: signed? && wrap)
          op == :sub && !signed? ? value.as_uint : value
        end
      end

      def <<(amount) = shift(amount, true)
      def >>(amount) = shift(amount, false)

      def shift(amount, left)
        if amount.is_a?(Value)
          raise Error, 'Shift count must be unsigned' unless %i[uint bool].include?(amount.type.kind)
          raise Error, 'Excessive dynamic shift width' if left && amount.width >= 24
          w = left ? width + (1 << amount.width) - 1 : width
          prim(left ? :dshl : :dshr, signed? ? sint(w) : uint(w), amount)
        else
          raise Error, 'Invalid shift amount' unless amount.is_a?(Integer) && amount.between?(0, Type::MAX_WIDTH)
          w = left ? width + amount : [width - amount, signed? ? 1 : 0].max
          prim(left ? :shl : :shr, signed? ? sint(w) : uint(w), params: [amount])
        end
      end

      def pad(n)
        return self if n <= width
        prim(:pad, signed? ? sint(n) : uint(n), params: [n])
      end

      def resize(n)
        raise Error, 'Invalid resize' unless n.is_a?(Integer) && n >= (signed? ? 1 : 0)
        return pad(n) if n >= width
        return owner.lit(0, width: 0) if n.zero?
        reinterpret(bits(n - 1, 0))
      end

      def bits(hi = nil, lo = nil)
        return self[:bits] if hi.nil? && lo.nil? && type.fields&.key?(:bits)
        raise Error, 'Expected the high and low bit indices' unless hi.is_a?(Integer) && lo.is_a?(Integer)
        raise Error, "Invalid slice [#{hi}:#{lo}] of #{width} bits" unless 0 <= lo && lo <= hi && hi < width
        prim(:bits, uint(hi - lo + 1), params: [hi, lo])
      end

      def head(n)
        raise Error, 'Invalid head size' unless n.between?(0, width)
        prim(:head, uint(n), params: [n])
      end

      def tail(n)
        raise Error, 'Invalid tail size' unless n.between?(0, width)
        prim(:tail, uint(width - n), params: [n])
      end

      def [](key, low = nil)
        return owner.select_member(self, key) if type.aggregate?
        return bits(key, low) if low
        if key.is_a?(Range)
          high, low = [key.begin, key.end].minmax.reverse
          return bits(key.exclude_end? ? high - 1 : high, low)
        end
        return (as_uint >> key)[0] if key.is_a?(Value)

        prim(:bits, bool, params: [checked_bit(key), key])
      end

      def checked_bit(index)
        raise Error, "Invalid bit #{index} in #{width} bits" unless index.is_a?(Integer) && index.between?(0, width - 1)
        index
      end

      def each
        return enum_for(:each) unless block_given?
        type.keys.each { |key| yield self[key] }
      end

      def to_a = each.to_a

      def method_missing(name, *args, &block)
        return self[name] if args.empty? && !block && type.fields&.key?(name)
        super
      end

      def respond_to_missing?(name, priv = false) = type.fields&.key?(name) || super
    end
  end
end
