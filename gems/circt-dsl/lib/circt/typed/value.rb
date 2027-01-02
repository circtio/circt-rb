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

      def <=(rhs)
        return le(rhs) if direction == :source && type.integer?
        owner.connect(self, rhs)
      end

      def []=(key, rhs)
        owner.connect(self[key], rhs)
      end

      def concat(*args) = owner.cat(self, *args)
      def replicate(times) = owner.fill(times, self)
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

      def as_sint = type.aggregate? ? as_uint.as_sint : prim(:asSInt, sint)
      def as_clock = as_bool.prim(:asClock, clock_type)
      def as_async_reset = as_bool.prim(:asAsyncReset, async_reset)
      def as_type_of(other) = owner.unpack(as_uint, other.is_a?(Value) ? other.type : other)
      def to_signed = signed? ? self : prim(:cvt, sint)
      def named(name) = owner.local(name, self)
      def reduce_and = prim(:andr, bool)
      def reduce_or = prim(:orr, bool)
      def reduce_xor = prim(:xorr, bool)
      def ~ = reinterpret(prim(:not, uint))
      def ! = type.width == 1 ? as_bool.prim(:not, bool) : (self == 0)
      def -@ = owner.lit(0, signed: signed?) - self
      def neg_full = prim(:neg, sint)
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

      def +(rhs) = owner.dispatch_add(self, operand(rhs))

      { add_wrap: :add_wrap, :- => :sub_wrap, add_full: :add, sub_full: :sub, :* => :mul, :/ => :div, :% => :rem,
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
          return reinterpret(prim(op, uint, rhs)) if %i[and or xor].include?(op)
          wrap = %i[add_wrap sub_wrap].include?(op)
          value = prim(op, signed? ? sint : uint, rhs, signed: signed? && wrap)
          if op == :div || op == :rem
            # The DSL specifies zero for a zero divisor on every backend.
            value = owner.typed_mux(rhs.reduce_or, value, owner.lit(0, type: value.type))
            return value.resize(width) if op == :rem && !signed? && type.width
          end
          op == :sub && !signed? ? value.as_uint : value
        end
      end

      alias ule le
      alias uge >=

      # Fixed-width arithmetic interprets both operands as bit patterns at
      # the left operand's width. Shift amounts remain unsigned and uncut.
      {slt: :<, sle: :le, sgt: :>, sge: :>=, divs: :/, mods: :%}.each do |method, operator|
        define_method(method) do |rhs|
          bits = rhs.is_a?(Value) ? rhs.as_uint.resize(width) : owner.lit(rhs, width: width)
          result = as_sint.public_send(operator, bits.as_sint)
          %i[divs mods].include?(method) ? result.resize(width).as_uint : result
        end
      end

      def shrs(amount) = (as_sint >> amount).as_uint

      def <<(amount)
        if amount.is_a?(Value)
          raise Error, 'Shift count must be unsigned' unless %i[uint bool].include?(amount.type.kind)
          return prim(:dshlw, signed? ? sint : uint, amount)
        end
        return shift_left_full(amount) unless type.width
        return owner.lit(0, type: type) if amount.is_a?(Integer) && amount >= width
        shift_left_full(amount).resize(width)
      end

      def >>(amount)
        return shift_right_narrow(amount) if amount.is_a?(Value) || !type.width
        result = shift_right_narrow(amount)
        result.resize(width)
      end

      def shift_left_full(amount) = shift(amount, true)
      def shift_right_narrow(amount) = shift(amount, false)

      def shift(amount, left)
        if amount.is_a?(Value)
          raise Error, 'Shift count must be unsigned' unless %i[uint bool].include?(amount.type.kind)
          prim(left ? :dshl : :dshr, signed? ? sint : uint, amount)
        else
          raise Error, 'Invalid shift amount' unless amount.is_a?(Integer) && amount.between?(0, Type::MAX_WIDTH)
          prim(left ? :shl : :shr, signed? ? sint : uint, params: [amount])
        end
      end

      def pad(n)
        raise Error, 'Invalid pad size' unless n.is_a?(Integer) && n.between?(0, Type::MAX_WIDTH)
        return self if type.width && n <= width
        prim(:pad, signed? ? sint : uint, params: [n])
      end

      def resize(n, signed: signed?)
        raise Error, 'Invalid resize' unless n.is_a?(Integer) && n >= (signed? ? 1 : 0)
        return owner.lit(0, width: 0) if n.zero?
        return reinterpret(pad(n).bits(n - 1, 0)) unless type.width
        return as_sint.resize(n).as_uint if n > width && signed && !signed?
        return pad(n) if n >= width
        reinterpret(bits(n - 1, 0))
      end

      def bits(hi = nil, lo = nil)
        return self[:bits] if hi.nil? && lo.nil? && type.fields&.key?(:bits)
        raise Error, 'Expected the high and low bit indices' unless hi.is_a?(Integer) && lo.is_a?(Integer)
        unless 0 <= lo && lo <= hi && (!type.width || hi < width)
          raise Error, "Invalid slice [#{hi}:#{lo}] of #{type.width} bits"
        end
        prim(:bits, uint(hi - lo + 1), params: [hi, lo])
      end

      def head(n)
        raise Error, 'Invalid head size' unless n.is_a?(Integer) && n.between?(0, type.width || Type::MAX_WIDTH)
        prim(:head, uint(n), params: [n])
      end

      def tail(n)
        raise Error, 'Invalid tail size' unless n.is_a?(Integer) && n.between?(0, type.width || Type::MAX_WIDTH)
        prim(:tail, uint, params: [n])
      end

      def [](key, low = nil)
        return owner.select_member(self, key) if type.aggregate?
        return bits(key, low) if low
        if key.is_a?(Range)
          key = RHDL::DSL::BitRange.normalize(key)
          low, high = [key.begin, key.end].minmax
          return bits(high, low)
        end
        return (as_uint >> key)[0] if key.is_a?(Value)

        prim(:bits, bool, params: [checked_bit(key), key])
      end

      def checked_bit(index)
        unless index.is_a?(Integer) && index.between?(0, (type.width || Type::MAX_WIDTH) - 1)
          raise Error, "Invalid bit #{index} in #{type.width} bits"
        end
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
