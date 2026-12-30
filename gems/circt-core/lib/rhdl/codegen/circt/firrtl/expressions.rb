# frozen_string_literal: true

module RHDL
  module Codegen
    module CIRCT
      module FIRRTL
        # Every expression returned to a caller is a UInt of exactly the
        # elaborated width. FIRRTL can widen intermediate results, so waiting
        # for the final connect to truncate them changes nested expressions.
        module Expressions
          private

          BITWISE = { :& => 'and', :| => 'or', :^ => 'xor' }.freeze
          PREDICATES = { :== => 'eq', :!= => 'neq', :< => 'lt', :<= => 'leq', :> => 'gt', :>= => 'geq' }.freeze
          MAX_INLINE_BYTES = 512

          def prepare_expressions
            @expr_uses = Hash.new(0).compare_by_identity
            @expr_text = {}.compare_by_identity
            @memory_reads = []
            @expr_origins = {}.compare_by_identity
            @assigns.each do |target, node|
              walk_expr(node, index: true)
              @expr_origins[node] = @origins[target] if @origins[target]
            end
            @processes.each { |process| index_statements(process.statements) }
            @mod.write_ports.each do |write|
              [write.addr, write.data, write.enable].each { |node| walk_expr(node, index: true) }
            end
            @mod.instances.each do |instance|
              instance.connections.each { |port| walk_expr(port.signal, index: true) }
            end
          end

          def index_statements(statements)
            statements.each do |stmt|
              if stmt.is_a?(IR::If)
                walk_expr(stmt.condition, index: true)
                index_statements(stmt.then_statements)
                index_statements(stmt.else_statements)
              else
                walk_expr(stmt.expr, index: true)
              end
            end
          end

          # Iterative postorder avoids a Ruby stack frame per logic level.
          # First count incoming edges, once per module, and discover RAM ports.
          # Only render reachable expressions after their declarations exist.
          def walk_expr(root, index: false)
            return unless root.is_a?(IR::Expr)

            stack = [root]
            until stack.empty?
              node = stack.pop
              if node.equal?(:emit)
                value = stack.pop
                if index
                  @memory_reads << value if value.is_a?(IR::MemoryRead)
                else
                  text = render_expr(value)
                  if @expr_uses[value] > 1 || text.bytesize > MAX_INLINE_BYTES
                    text = bind_expr(value, text)
                  end
                  @expr_text[value] = text
                end
                next
              end
              next unless node.is_a?(IR::Expr)
              next if node.is_a?(IR::Signal) || node.is_a?(IR::Literal)

              if index
                @expr_uses[node] += 1
                next if @expr_uses[node] > 1
              else
                next if @expr_text.key?(node)
              end
              stack << node << :emit
              case node
              when IR::UnaryOp then stack << node.operand
              when IR::BinaryOp then stack << node.right << node.left
              when IR::Mux then stack << node.when_false << node.when_true << node.condition
              when IR::Slice then stack << node.base
              when IR::Resize then stack << node.expr
              when IR::Concat then stack.concat(node.parts.reverse)
              when IR::Case
                stack << node.default
                # Each key becomes a separate mux, even for grouped cases.
                node.cases.each do |keys, branch|
                  Array(keys).each { stack << branch << node.selector }
                end
              when IR::MemoryRead then stack << node.addr
              else raise ArgumentError, "Unsupported FIRRTL expression: #{node.class}"
              end
            end
          end

          def bind_expr(value, text)
            id = fresh('_expr')
            # Lowering retains the node's location when a long expression
            # moves out of its connect. A shared value has no single owner.
            origin = @expr_origins[value] if @expr_uses[value] == 1
            @lines << "    node #{id} = #{text}#{loc(origin)}"
            id
          end

          def valid_width?(width)
            width.is_a?(Integer) && width.positive?
          end

          def literal(value, width)
            raise ArgumentError, "Invalid FIRRTL literal width #{width.inspect}" unless valid_width?(width)

            "UInt<#{width}>(#{value.to_i & ((1 << width) - 1)})"
          end

          def resize(text, from, to)
            unless valid_width?(from) && valid_width?(to)
              raise ArgumentError, "Invalid FIRRTL width change #{from} to #{to}"
            end
            return text if from == to

            from < to ? "pad(#{text}, #{to})" : "bits(#{text}, #{to - 1}, 0)"
          end

          def expr(node)
            case node
            when IR::Signal then signal(node.name, node.width)
            when IR::Literal then literal(node.value, node.width)
            when IR::Expr
              walk_expr(node) unless @expr_text.key?(node)
              @expr_text.fetch(node)
            else raise ArgumentError, "Unsupported FIRRTL expression: #{node.class}"
            end
          end

          def resized(node, width)
            resize(expr(node), node.width, width)
          end

          def render_expr(node)
            w = node.width
            raise ArgumentError, "Invalid FIRRTL expression width #{w.inspect}" unless valid_width?(w)

            case node
            when IR::UnaryOp then unary_expr(node)
            when IR::BinaryOp then binary_expr(node)
            when IR::Mux
              "mux(#{expr(node.condition)}, #{resized(node.when_true, w)}, #{resized(node.when_false, w)})"
            when IR::Slice
              low = [node.range.begin, node.range.end - (node.range.exclude_end? ? 1 : 0)].min
              return literal(0, w) if low >= node.base.width

              bits = [w, node.base.width - low].min
              resize("bits(#{expr(node.base)}, #{low + bits - 1}, #{low})", bits, w)
            when IR::Resize then resized(node.expr, w)
            when IR::Concat
              return literal(0, w) if node.parts.empty?
              return resized(node.parts.first, w) if node.parts.one?

              resize("cat(#{node.parts.map { |part| expr(part) }.join(', ')})", node.parts.sum(&:width), w)
            when IR::Case then case_expr(node)
            when IR::MemoryRead then memory_read(node)
            else raise ArgumentError, "Unsupported FIRRTL expression: #{node.class}"
            end
          end

          def unary_expr(node)
            op = node.op.to_sym
            w = node.width
            arg = node.operand
            case op
            when :~ then "not(#{resized(arg, w)})"
            when :-, :-@ then resize("sub(#{literal(0, w)}, #{resized(arg, w)})", w + 1, w)
            when :! then resize("not(orr(#{expr(arg)}))", 1, w)
            when :reduce_and then resize("andr(#{expr(arg)})", 1, w)
            when :reduce_or then resize("orr(#{expr(arg)})", 1, w)
            when :reduce_xor, :^ then resize("xorr(#{expr(arg)})", 1, w)
            else raise ArgumentError, "Unsupported FIRRTL unary operator #{op.inspect}"
            end
          end

          def binary_expr(node)
            op = node.op.to_sym
            a = node.left
            b = node.right
            w = node.width
            width = [a.width, b.width].max
            if (pred = PREDICATES[op])
              return resize("#{pred}(#{expr(a)}, #{expr(b)})", 1, w)
            elsif (signed = IR::BinaryOp::SIGNED_PREDICATES[op])
              return resize("#{PREDICATES.fetch(signed)}(asSInt(#{expr(a)}), asSInt(#{resized(b, a.width)}))", 1, w)
            elsif (bitwise = BITWISE[op])
              return resize("#{bitwise}(#{expr(a)}, #{expr(b)})", width, w)
            end

            case op
            when :+ then resize("add(#{expr(a)}, #{expr(b)})", width + 1, w)
            when :-
              # Widen a subtraction before it wraps when the destination is wider.
              width = [width, w - 1].max
              resize("sub(#{resized(a, width)}, #{resized(b, width)})", width + 1, w)
            when :* then resize("mul(#{expr(a)}, #{expr(b)})", a.width + b.width, w)
            when :/, :%, :divs, :mods then division_expr(node)
            when :<<, :>>, :'>>>' then shift_expr(node)
            else raise ArgumentError, "Unsupported FIRRTL binary operator #{op.inspect}"
            end
          end

          def division_expr(node)
            lhs = expr(node.left)
            signed = node.signed?
            width = node.left.width
            divisor_width = signed ? width : node.right.width
            divisor = resized(node.right, divisor_width)
            quotient = %i[/ divs].include?(node.op.to_sym)
            op = quotient ? 'div' : 'rem'
            if signed
              text = "asUInt(#{op}(asSInt(#{lhs}), asSInt(#{divisor})))"
              width += 1 if quotient
            else
              text = "#{op}(#{lhs}, #{divisor})"
              width = [width, divisor_width].min unless quotient
            end
            result = resize(text, width, node.width)
            # The Ruby interpreter defines division and remainder by zero as zero.
            "mux(orr(#{divisor}), #{result}, #{literal(0, node.width)})"
          end

          def shift_expr(node)
            left = node.op.to_sym == :<<
            count = node.right
            count = count.expr while count.is_a?(IR::Resize) && count.width > count.expr.width
            amount = expr(count)
            # A wider count would widen both operands during HW lowering.
            # Saturate before narrowing it to preserve overshifts.
            limit = left ? node.width : node.left.width
            if count.width > limit
              bits = limit.bit_length
              amount = "mux(geq(#{amount}, #{literal(limit, count.width)}), " \
                       "#{literal(limit, bits)}, #{resize(amount, count.width, bits)})"
            end
            if left
              # dshlw shifts within the requested width. Plain dshl creates
              # temporary wide integers even if followed by a truncation.
              return "dshlw(#{resized(node.left, node.width)}, #{amount})"
            end

            value = expr(node.left)
            result = node.signed? ? "asUInt(dshr(asSInt(#{value}), #{amount}))" : "dshr(#{value}, #{amount})"
            resize(result, node.left.width, node.width)
          end

          def case_expr(node)
            result = node.default ? resized(node.default, node.width) : literal(0, node.width)
            return result if node.cases.empty?

            selector = expr(node.selector)
            node.cases.reverse_each do |keys, branch|
              value = resized(branch, node.width)
              Array(keys).each do |key|
                next if key.negative? || key.bit_length > node.selector.width

                match = "eq(#{selector}, #{literal(key, node.selector.width)})"
                result = "mux(#{match}, #{value}, #{result})"
                result = bind_expr(node, result) if result.bytesize > MAX_INLINE_BYTES
              end
            end
            result
          end
        end
      end
    end
  end
end
