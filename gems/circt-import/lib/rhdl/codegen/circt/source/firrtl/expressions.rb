# frozen_string_literal: true

module RHDL
  module Codegen
    module CIRCT
      module Source
        module FIRRTL
          # The Ruby DSL carries bit vectors. FIRRTL determines sign extension
          # and the width of each intermediate *before* it is consumed.
          module Expressions
            Value = Struct.new(:type, :code, :name, :children, :number, keyword_init: true) do
              def width = type.fetch(:width)
              def signed? = type[:kind] == :sint
              def aggregate? = !children.nil?

              def expr
                raise ArgumentError, "Expected a scalar, got #{type[:type]}" if aggregate?
                raise ArgumentError, 'FIRRTL invalid value affects observable logic' unless code

                code
              end
            end

            BITWISE = { 'and' => '&', 'or' => '|', 'xor' => '^' }.freeze
            REDUCTIONS = { 'andr' => 'and', 'orr' => 'or', 'xorr' => 'xor' }.freeze
            COMPARES = { 'lt' => ['<', 'slt'], 'leq' => ['ule', 'sle'],
                         'gt' => ['>', 'sgt'], 'geq' => ['uge', 'sge'],
                         'eq' => ['==', '=='], 'neq' => ['!=', '!='] }.freeze

            private

            def expr(type, code)
              Value.new(type: type, code: code)
            end

            def literal(type, number)
              n = number & ((1 << type[:width]) - 1)
              Value.new(type: type, code: "lit(#{n}, width: #{type[:width]})", number: n)
            end

            def integer(value)
              n = value.number
              value.signed? && n[value.width - 1] == 1 ? n - (1 << value.width) : n
            end

            def slice(code, hi, lo)
              hi == lo ? "#{code}[#{hi}]" : "#{code}[#{hi}..#{lo}]"
            end

            def resize(value, width)
              return value.expr if width == value.width
              return literal({ width: width }, integer(value)).expr if value.number
              return slice(value.expr, width - 1, 0) if width < value.width

              extension = width - value.width
              high = if value.signed?
                       "#{value.expr}[#{value.width - 1}].replicate(#{extension})"
                     else
                       "lit(0, width: #{extension})"
                     end
              "cat(#{high}, #{value.expr})"
            end

            def fit(value, target)
              return value if value.type == target
              return literal(target, integer(value)) if value.number

              expr(target, resize(value, target[:width]))
            end

            def comparison(op, a, b)
              kind = COMPARES.fetch(op)[a.signed? ? 1 : 0]
              width = [a.width, b.width].max
              x, y = resize(a, width), resize(b, width)
              kind.match?(/[a-z]/) ? "#{x}.#{kind}(#{y})" : "(#{x} #{kind} #{y})"
            end

            def operation(op, attrs, args, type)
              raise ArgumentError, "Unsupported FIRRTL statement #{op}" unless type

              a, b, c = args
              width = type[:width]
              amount = attrs['amount']
              # CIRCT can insert a pad after an empty slice. The discarded
              # bits do not contribute to the padded value.
              return literal(type, 0) if width == 0 && %w[shr head tail].include?(op)

              case op
              when 'constant' then return literal(type, attrs.fetch('value'))
              when 'invalidvalue' then return Value.new(type: type)
              when 'mux' then return select(a, b, c, type)
              when 'subaccess' then return indexed(a, b, type)
              end
              code = case op
                     when 'asUInt', 'asSInt', 'asClock', 'asAsyncReset', 'constCast', 'cvt', 'pad'
                       resize(a, width)
                     when 'bits' then slice(a.expr, attrs.fetch('hi'), attrs.fetch('lo'))
                     when 'head' then slice(a.expr, a.width - 1, a.width - amount)
                     when 'tail' then slice(a.expr, width - 1, 0)
                     when 'cat' then "cat(#{a.expr}, #{b.expr})"
                     when 'not' then "(~#{a.expr})"
                     when 'neg' then "(lit(0, width: #{width}) - #{resize(a, width)})"
                     when *REDUCTIONS.keys then "reduce_#{REDUCTIONS.fetch(op)}(#{a.expr})"
                     when *COMPARES.keys then comparison(op, a, b)
                     when *BITWISE.keys then "(#{resize(a, width)} #{BITWISE.fetch(op)} #{resize(b, width)})"
                     when 'add'
                       # DSL addition grows one unsigned carry bit. A signed
                       # FIRRTL sum needs both signs extended into that bit.
                       input = a.signed? ? width : width - 1
                       sum = "(#{resize(a, input)} + #{resize(b, input)})"
                       a.signed? ? slice(sum, width - 1, 0) : sum
                     when 'sub' then "(#{resize(a, width)} - #{resize(b, width)})"
                     when 'mul'
                       "(#{resize(a, width)} * #{resize(b, width)})[#{width - 1}..0]"
                     when 'div', 'rem' then quotient(op, a, b, width)
                     when 'shl'
                       amount.zero? ? a.expr : "cat(#{a.expr}, lit(0, width: #{amount}))"
                     when 'shr'
                       slice(a.expr, a.width - 1, [amount, a.width - 1].min)
                     when 'dshl', 'dshlw' then "(#{resize(a, width)} << #{b.expr})"
                     when 'dshr' then a.signed? ? "#{a.expr}.shrs(#{b.expr})" : "(#{a.expr} >> #{b.expr})"
                     else raise ArgumentError, "Unsupported FIRRTL primitive #{op}"
                     end
              expr(type, code)
            end

            def quotient(op, a, b, width)
              bits = [width, a.width, b.width].max
              x, y = resize(a, bits), resize(b, bits)
              result = if a.signed?
                         "#{x}.#{op == 'div' ? 'divs' : 'mods'}(#{y})"
                       else
                         "(#{x} #{op == 'div' ? '/' : '%'} #{y})"
                       end
              width == bits ? result : slice(result, width - 1, 0)
            end

            def select(condition, yes, no, type)
              if yes.aggregate?
                parts = yes.children.zip(no.children).each_with_index.map do |(x, y), index|
                  child_type = type[:element] || type.fetch(:fields).fetch(index).fetch(:type_info)
                  select(condition, x, y, child_type)
                end
                return Value.new(type: type, children: parts)
              end
              return fit(yes, type) if yes.expr == no.expr
              return fit(condition, type) if yes.number == 1 && no.number == 0 && type[:width] == 1

              expr(type, "mux(#{condition.expr}, #{resize(yes, type[:width])}, #{resize(no, type[:width])})")
            end

            def indexed(vector, index, type)
              elements = vector.children
              raise ArgumentError, 'Empty FIRRTL vector' if elements.empty?
              unless (elements.size & (elements.size - 1)).zero?
                raise ArgumentError, 'Dynamic indexing requires a power-of-two vector'
              end

              # FIRRTL ignores high index bits. Split the vector in halves so
              # the generated selection depth is logarithmic.
              return elements.first if elements.one?

              mid = elements.size / 2
              bit = mid.bit_length - 1
              lo = indexed(Value.new(children: elements.first(mid)), index, type)
              return lo if bit >= index.width

              hi = indexed(Value.new(children: elements.last(mid)), index, type)
              select(expr({ kind: :uint, width: 1 }, "#{index.expr}[#{bit}]"), hi, lo, type)
            end
          end
        end
      end
    end
  end
end
