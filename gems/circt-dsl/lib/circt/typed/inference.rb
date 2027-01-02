# frozen_string_literal: true

module CIRCT
  module Typed
    # Independently solve the same width constraints as FIRRTL for the
    # dependency-free evaluator. Keep declarations unchanged in the native
    # graph so compiler regressions cannot be hidden by Ruby's inference.
    class Definition
      def constrain(root, path, source)
        declared = @unsized[root]
        return false unless declared && source&.width
        current = @types[root]
        widened = widen(declared, current, path, source.width)
        return false if widened.equal?(current)
        @types[root] = widened
        true
      end

      def widen(declared, current, path, width)
        if path.empty?
          return current if declared.width || (current.width && current.width >= width)
          return current.with(width: width)
        end
        key, *rest = path
        prior = current[key]
        child = widen(declared[key], prior, rest, width)
        return current if child.equal?(prior)
        return current.with(element: child) if current.kind == :vec
        current.with(fields: current.fields.merge(key => child))
      end

      def register_initial(id, init)
        return unless init && @unsized.key?(id)
        @types[init].each_leaf { |path, ty, _| constrain(id, path, ty) }
      end

      def infer_widths
        return if @unsized.empty?
        (@items.length + 1).times do
          # Selected fields, named aliases and arithmetic can precede a
          # wider conditional driver of their source.
          @items.each_with_index do |expr, id|
            case expr[:op]
            when :field, :at, :index
              value = @values[id]
              @types[id] = @types[value.root][*value.path].with(flip: false)
            when :node, :domain_cast then @types[id] = @types[expr[:arg]]
            when :prim
              width = inferred_primitive_width(expr)
              @types[id] = @types[id].with(width: width) if width && width != @types[id].width
            end
          end
          changed = false
          @unsized.each_key do |root|
            @drivers.fetch(root, []).each do |path, _, source|
              changed = true if source && constrain(root, path, @types[source])
            end
          end
          unless changed
            check_inferred_operands
            @unsized.each_key do |id|
              next if @types[id].width
              item = @items[id]
              raise Error, "#{name}.#{item[:name]}: unable to infer width at #{item[:loc]&.join(':')}"
            end
            return
          end
        end
        raise Error, "#{name}: width constraints do not converge"
      end

      # A selection may be built before its input is fully driven. Check
      # against the final width after all conditional drivers are known.
      def check_inferred_operands
        @items.each do |expr|
          next unless expr[:op] == :prim && %i[bits head tail].include?(expr[:name])
          width = @types.fetch(expr[:args].first).width
          count = expr[:params].first + (expr[:name] == :bits ? 1 : 0)
          next if !width || count <= width
          raise Error, "Invalid #{expr[:name]} for #{width} bits at #{expr[:loc]&.join(':')}"
        end
      end

      def inferred_primitive_width(expr)
        first, *rest = expr[:args].map { |id| @types[id] }
        a, b, c = [first, *rest].map(&:width)
        n = expr[:params].first
        return if a.nil? || rest.any? { |t| t.width.nil? }
        case expr[:name]
        when :add_wrap, :sub_wrap, :and, :or, :xor then [a, b].max
        when :add, :sub then [a, b].max + 1
        when :mul, :cat then a + b
        when :div then first.signed? ? a + 1 : a
        when :rem then [a, b].min
        when :neg then a + 1
        when :shl then a + n
        when :shr then [a - n, first.signed? ? 1 : 0].max
        when :dshl
          raise Error, 'Excessive dynamic shift width' if b >= 24
          a + (1 << b) - 1
        when :pad then [a, n].max
        when :tail then [a - n, 0].max
        when :cvt then first.signed? ? a : a + 1
        when :asUInt, :asSInt, :dshr, :dshlw, :not then a
        when :mux then [b, c].max
        end
      end
    end
  end
end
