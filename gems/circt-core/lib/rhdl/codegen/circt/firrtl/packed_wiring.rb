# frozen_string_literal: true

module RHDL
  module Codegen
    module CIRCT
      module FIRRTL
        # FIRRTL checks feedback on whole words. Two buses can exchange
        # disjoint ranges without forming a hardware loop. Resolve just
        # the affected wiring before submitting the circuit to firtool.
        class PackedWiring
          def self.resolve!(assigns, widths)
            return unless assigns.each_value.any? { |node| node.is_a?(IR::Concat) || node.is_a?(IR::Slice) || node.is_a?(IR::Resize) }

            # Remove acyclic inputs first. A packed connection can be many
            # thousands of aliases away from the bus that references it.
            uses = Hash.new { |hash, source| hash[source] = [] }
            waiting = {}
            assigns.each do |key, node|
              sources = references(node, assigns)
              sources.each { |name| uses[name] << key }
              waiting[key] = sources.size
            end
            ready = waiting.select { |_, count| count.zero? }.keys
            until ready.empty?
              name = ready.pop
              waiting.delete(name)
              uses.fetch(name, []).each { |key| ready << key if (waiting[key] -= 1).zero? }
            end
            return if waiting.empty?

            new(assigns.slice(*waiting.keys), widths).resolve_into(assigns)
          end

          # Stop at logic operations. Their inputs remain subject to the
          # compiler's ordinary combinational and sequential checks.
          def self.references(root, assigns)
            names = []
            seen = {}.compare_by_identity
            stack = [root]
            until stack.empty?
              node = stack.pop
              next if seen[node]

              seen[node] = true
              case node
              when IR::Signal
                name = node.name.to_s
                names << name if assigns.key?(name)
              when IR::Slice then stack << node.base
              when IR::Resize then stack << node.expr
              when IR::Concat then stack.concat(node.parts)
              end
            end
            names.uniq
          end
          private_class_method :references

          def initialize(wires, widths)
            @wires = wires
            @widths = widths
          end

          def resolve_into(assigns)
            @wires.each do |name, value|
              next if value.is_a?(IR::Signal)

              assigns[name] = expand(value, @widths.fetch(name))
            end
          end

          # Walk only the bits selected at each connection. Push low slices
          # first, so their high-to-low output order is correct for cat.
          def expand(root, bits)
            path = {}
            parts = []
            stack = [[root, 0, bits]]
            until stack.empty?
              node, low, count = stack.pop
              if node == :leave
                path.delete(low)
                next
              end

              available = node.width
              available = [available, @widths.fetch(node.name.to_s, available)].min if node.is_a?(IR::Signal)
              valid = (available - low).clamp(0, count)
              parts << IR::Literal.new(value: 0, width: count - valid) if valid < count
              next if valid.zero?

              if node.is_a?(IR::Signal) && (driver = @wires[node.name.to_s])
                key = [node.name, low, valid]
                raise FrontendError, "FIRRTL combinational cycle through #{node.name}[#{low}]" if path[key]

                path[key] = true
                stack << [:leave, key] << [driver, low, valid]
              elsif node.is_a?(IR::Resize)
                stack << [node.expr, low, valid]
              elsif node.is_a?(IR::Slice)
                last = node.range.end - (node.range.exclude_end? ? 1 : 0)
                stack << [node.base, low + [node.range.begin, last].min, valid]
              elsif node.is_a?(IR::Concat)
                offset = 0
                node.parts.reverse_each do |part|
                  start = [low, offset].max
                  stop = [low + valid, offset + part.width].min
                  stack << [part, start - offset, stop - start] if start < stop
                  offset += part.width
                  break if offset >= low + valid
                end
                pad = low + valid - [low, offset].max
                parts << IR::Literal.new(value: 0, width: pad) if pad.positive?
              elsif low.zero? && valid == node.width
                parts << node
              else
                parts << IR::Slice.new(base: node, range: low..(low + valid - 1), width: valid)
              end
            end
            parts.one? ? parts.first : IR::Concat.new(parts: parts, width: bits)
          end
        end
      end
    end
  end
end
