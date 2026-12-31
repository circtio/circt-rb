# frozen_string_literal: true

module CIRCT
  module Typed
    # Validate adapters before driving any leaf. A selector is either one
    # field name, an integer lane or a path such as [:bits, :data].
    class InterfaceConnection
      def initialize(dst, src, mode, waive: [], exclude: [], squeeze: [])
        @dst, @src, @mode = dst, src, mode
        @waive, @exclude, @squeeze = [waive, exclude, squeeze].map { |s| selectors(s) }
      end

      def apply
        left, right = [@dst, @src].map do |side|
          side.type.each_leaf.to_h { |path, type, flip| [path, [type, flip]] }
        end
        paths = left.keys | right.keys
        (@waive + @exclude + @squeeze).each do |selector|
          unless paths.any? { |path| prefix?(path, selector) }
            raise Error, "Unknown interface member #{selector.inspect}"
          end
        end
        pairs = paths.filter_map do |path|
          next if @exclude.any? { |s| prefix?(path, s) }
          if !left.key?(path) || !right.key?(path)
            next if @waive.any? { |s| prefix?(path, s) }
            raise Error, "Interface member #{path.inspect} is absent from one side"
          end
          _, flipped = left.fetch(path)
          if @mode != :mono && flipped != right.fetch(path).last
            raise Error, "Mismatched interface direction at #{path.inspect}"
          end
          next if (@mode == :aligned && flipped) || (@mode == :flipped && !flipped)
          sink, source = path.reduce(@dst, :[]), path.reduce(@src, :[])
          if @mode != :mono && !path.empty?
            flipped = !flipped if @dst.direction == :source && @src.direction == :sink
            sink, source = source, sink if flipped
          end
          @dst.owner.check_types(sink.type, source.type)
          if sink.type.width && source.type.width && source.width > sink.width &&
             @squeeze.none? { |s| prefix?(path, s) }
            raise Error, "Cannot narrow #{source.inspect} to #{sink.inspect} without squeeze"
          end
          [sink, source]
        end
        pairs.each { |sink, source| @dst.owner.assign(sink, source) }
        @dst
      end

      private

      def selectors(spec)
        return [[]] if spec == :all || spec.equal?(true)
        Array(spec).map { |path| Array(path).map { |k| k.is_a?(String) ? k.to_sym : k } }
      end

      def prefix?(path, selector) = path.take(selector.size) == selector
    end

    class Type
      def safe(value)
        unless kind == :enum && value.is_a?(Value) && %i[uint bool].include?(value.type.kind) && value.width <= width
          raise Error, 'A safe enum cast needs an unsigned value within its width'
        end
        result = value.as_type_of(self)
        [result, result.valid_enum?]
      end
    end

    class Value
      def one_of(*members)
        members = members.flatten
        return owner.lit(false) if members.empty?
        owner.balanced_reduce(members.map { |m| self == m }, &:|)
      end

      def enum_names
        raise Error, 'Expected an enum value' unless type.kind == :enum
        type.codes.keys
      end

      def valid_enum? = one_of(*enum_names)
      def name_contains(part) = one_of(*enum_names.select { |key| key.to_s.include?(part.to_s) })

      def next_enum
        names = enum_names
        owner.priority_mux(names.zip(names.rotate).map { |old, new_key| [self == old, owner.lit(new_key, type: type)] })
      end
    end

    class Definition
      def reg_init(name, value, type: nil, **options)
        initial = coerce_value(value, type, exact: true)
        reg(name, type || initial.type.passive, init: initial, **options)
      end
    end
  end
end
