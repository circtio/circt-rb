# frozen_string_literal: true

module RHDL
  module Codegen
    module CIRCT
      # Resolve an elaborated assignment once, with identical semantics for
      # FIRRTL and low-level hand-built hardware modules.
      module Drivers
        private

        # A blocking write to a slice preserves the other bits temporarily.
        # Only feed the old word back if some bit can survive the complete
        # chain of updates. Otherwise Arcilator sees a combinational cycle.
        def feedback_mask(expr, name, memo = {}.compare_by_identity)
          return memo[expr] if memo.key?(expr)

          width_mask = (1 << expr.width) - 1
          memo[expr] = width_mask
          bits = case expr
                 when IR::Literal then 0
                 when IR::Signal then expr.name.to_s == name ? width_mask : 0
                 when IR::Mux
                   if feedback_mask(expr.condition, name, memo).zero?
                     feedback_mask(expr.when_true, name, memo) | feedback_mask(expr.when_false, name, memo)
                   else
                     width_mask
                   end
                 when IR::BinaryOp
                   left = feedback_mask(expr.left, name, memo)
                   right = feedback_mask(expr.right, name, memo)
                   binary_feedback_mask(expr, left | right, width_mask)
                 when IR::Concat
                   expr.parts.reduce(0) do |mask, part|
                     (mask << part.width) | feedback_mask(part, name, memo)
                   end
                 when IR::Slice
                   last = expr.range.end - (expr.range.exclude_end? ? 1 : 0)
                   feedback_mask(expr.base, name, memo) >> [expr.range.begin, last].min
                 when IR::Resize then feedback_mask(expr.expr, name, memo)
                 else IR.references_signal?(expr, name) ? width_mask : 0
                 end
          memo[expr] = bits & width_mask
        end

        def binary_feedback_mask(expr, bits, width_mask)
          return 0 if bits.zero?
          return width_mask unless %i[& | ^].include?(expr.op.to_sym)

          constant = [expr.left, expr.right].find { |operand| operand.is_a?(IR::Literal) }
          return bits unless constant

          value = constant.value & ((1 << constant.width) - 1)
          case expr.op.to_sym
          when :& then bits & value
          when :| then bits & ~value
          else bits
          end
        end

        def preferred_assigned_expr(target_name, exprs)
          candidates = Array(exprs).compact
          return IR::Literal.new(value: 0, width: 1) if candidates.empty?

          non_self = candidates.reject { |expr| IR.references_signal?(expr, target_name) }
          candidates = non_self unless non_self.empty?

          non_default = candidates.reject { |expr| zero_literal?(expr) }
          candidates = non_default unless non_default.empty?

          non_literals = candidates.reject { |expr| expr.is_a?(IR::Literal) }
          if non_literals.length == 1 && non_literals.length != candidates.length
            preferred_width =
              if non_literals.first.respond_to?(:width) && non_literals.first.width
                non_literals.first.width
              else
                find_width(target_name)
              end
            return non_literals.first if preferred_width.to_i > 1
          end

          if candidates.length > 1
            width = find_width(target_name)
            return combine_assigned_exprs(candidates, width)
          end

          candidates.max_by { |expr| [assign_expr_priority(expr), expr.object_id] }
        end

        def combine_assigned_exprs(exprs, width)
          Array(exprs).compact.reduce do |lhs, rhs|
            IR::BinaryOp.new(
              op: :'|',
              left: lhs,
              right: rhs,
              width: width
            )
          end
        end

        def assign_expr_priority(expr)
          case expr
          when IR::Literal
            zero_literal?(expr) ? 0 : 1
          when IR::Signal
            2
          else
            3
          end
        end

        def zero_literal?(expr)
          expr.is_a?(IR::Literal) && expr.value.to_i.zero?
        end
      end
    end
  end
end
