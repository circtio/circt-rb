# frozen_string_literal: true

module CIRCT
  module Typed
    class Definition
      # Keep the same nested control structure for native last-connect
      # resolution. The reference model indexes writes by destination.
      class Conditional
        def initialize(owner, statement, guards)
          @owner, @statement, @guards = owner, statement, guards
        end

        def otherwise(&block)
          raise Error, 'Duplicate otherwise branch' unless @statement[:otherwise].empty?
          @owner.in_branch(@statement, false, guards: @guards, &block)
        end

        def elsewhen(cond, &block)
          otherwise { when_(cond, &block) }
        end
      end

      def when_(cond, &block)
        cond = coerce_value(cond, bool)
        raise Error, "Expected Bool condition, got #{cond.type.inspect}" unless cond.type.integer? && cond.width == 1
        stmt = { op: :when, cond: cond.id, then: [], otherwise: [], loc: origin }
        @current << stmt
        in_branch(stmt, true, &block)
        Conditional.new(self, stmt, @branches)
      end

      def in_branch(stmt, test, guards: @branches, &block)
        previous, outer = @current, @branches
        @current = stmt.fetch(test ? :then : :otherwise)
        @branches = guards + [[stmt[:cond], test]]
        instance_exec(&block)
      ensure
        @branches = outer
        @current = previous
      end

      def switch(value, &block)
        previous = @switch
        @switch = [owned(value), nil, {}]
        instance_exec(&block)
      ensure
        @switch = previous
      end

      def on(*choices, &block)
        raise Error, 'Use on inside switch with at least one case' unless @switch && !choices.empty?
        value, prior, seen = @switch
        matches = choices.map do |label|
          raise Error, "Duplicate case #{label.inspect}" if seen.key?(label)
          seen[label] = true
          label.respond_to?(:matches?) ? label.matches?(value) : value == label
        end.reduce(:|)
        @switch[1] = prior ? prior.elsewhen(matches, &block) : when_(matches, &block)
      end

      def default(&block)
        raise Error, 'Use default after a switch case' unless @switch && @switch[1]
        @switch[1].otherwise(&block)
      end

      def connect(dst, src, mode: :bulk, strict: false, **options)
        owned(dst)
        if !@sequential && negative_integer?(src) && dst.type.integer? && !dst.type.signed? && !dst.type.codes
          src = lit(src, width: dst.width)
        end
        src = coerce_value(src, dst.type)
        raise Error, "Invalid connection mode #{mode}" unless %i[bulk mono aligned flipped].include?(mode)
        return InterfaceConnection.new(dst, src, mode, **options).apply if strict || !options.empty?
        check_types(dst.type, src.type)
        if dst.type.aggregate?
          dst.type.each_leaf do |path, _, reverse|
            next if (mode == :aligned && reverse) || (mode == :flipped && !reverse)
            a = path.reduce(dst, :[])
            b = path.reduce(src, :[])
            if mode != :mono
              # Orientation is relative to the consumer. A ready/valid
              # interface as a whole is reversed when the RHS is the sink.
              reverse = !reverse if dst.direction == :source && src.direction == :sink
              a, b = b, a if reverse
            end
            assign(a, b)
          end
        else
          assign(dst, src)
        end
        dst
      end

      def assign(dst, src)
        raise Error, "Cannot drive read-only #{dst.inspect} at #{origin.join(':')}" if dst.direction == :source
        check_types(dst.type, src.type)
        raise Error, 'Use attach for analog connections' if dst.type.kind == :analog
        src = source_value(src)
        if @bounded_vectors.key?(dst.root) && dst.path.last.is_a?(Value)
          return assign_lane(dst, src)
        end
        constrain(dst.root, dst.path, src.type)
        store_assignment(dst, src, origin)
      end

      def invalidate(dst)
        owned(dst)
        if dst.type.aggregate?
          dst.type.each_leaf do |path, _, _|
            leaf = path.reduce(dst, :[])
            invalidate(leaf) unless leaf.direction == :source
          end
        else
          raise Error, 'Cannot invalidate a source' if dst.direction == :source
          loc = origin
          record_driver(dst, nil, loc)
          @current << { op: :invalidate, dst: dst.id, loc: loc }
        end
        dst
      end

      def record_driver(dst, id, location)
        (@drivers[dst.root] ||= []) << [dst.path, @branches.dup, id, location]
      end

      def typed_mux(cond, yes, no)
        cond = coerce_value(cond, bool)
        raise Error, 'Expected an integer mux selector' unless cond.type.integer?
        # Classic selectors are true for every nonzero bit pattern. FIRRTL
        # requires a single UInt bit, including for a signed selector.
        cond = cond.reduce_or unless cond.type.width == 1 && !cond.signed?
        yes = coerce_value(yes, no.is_a?(Value) ? no.type : nil)
        no = coerce_value(no, yes.type)
        type = common_type(yes.type, no.type)
        if type.aggregate?
          result = wire(unique('mux'), type.passive)
          yes.type.each_leaf do |path, _, _|
            connect(path.reduce(result, :[]), typed_mux(cond, path.reduce(yes, :[]), path.reduce(no, :[])))
          end
          return result
        end
        prim(:mux, type, cond, yes, no)
      end

      def aggregate_eq(lhs, rhs)
        check_types(lhs.type, owned(rhs).type)
        lhs.type.each_leaf.map { |path, _, _| path.reduce(lhs, :[]) == path.reduce(rhs, :[]) }.reduce(:&) || lit(true)
      end

      def cat(*parts)
        args = parts.flatten.map { |arg| coerce_value(arg).as_uint }
        return lit(0, width: 0) if args.empty?
        args.reduce { |a, b| prim(:cat, uint, a, b) }
      end

      def pack(value)
        return value if value.type.kind == :uint
        return prim(:asUInt, uint, value) unless value.type.aggregate?
        members = value.to_a
        members.reverse! if %i[vec mixed_vec].include?(value.type.kind)
        cat(*members)
      end

      def unpack(value, type)
        type = type.resolve(self).passive
        value = owned(value).as_uint.resize(type.width)
        case type.kind
        when :uint then value
        when :bool then value.as_bool
        when :sint then value.as_sint
        when :clock then value.as_clock
        when :async_reset then value.as_async_reset
        when :enum then prim(:asUInt, type, value)
        when :vec, :bundle, :mixed_vec
          result = wire(unique('cast'), type)
          offset = 0
          keys = type.keys.to_a
          keys.reverse! if type.kind == :bundle
          keys.each do |key|
            size = type[key].width
            piece = size.zero? ? lit(0, width: 0) : value.bits(offset + size - 1, offset)
            connect(result[key], unpack(piece, type[key]))
            offset += size
          end
          result
        else raise Error, "Unsupported cast to #{type.inspect}"
        end
      end
    end
  end
end
