# frozen_string_literal: true

module RHDL
  module Codegen
    module CIRCT
      module FIRRTL
        # Keep vectors and bundles grouped until CIRCT scalarizes public
        # ports. The Ruby simulator and external ABI use the flat names.
        module Ports
          private

          def port_reference(port)
            return FIRRTL.sanitize(port.name) unless port.aggregate

            base = FIRRTL.sanitize(port.aggregate)
            field = port.member
            field.is_a?(Integer) ? "#{base}[#{field}]" : "#{base}.#{bundle_field(field)}"
          end

          def bundle_field(field)
            raw = field.to_s
            unless raw.match?(/\A[a-zA-Z0-9_$]+\z/)
              raise ArgumentError, "Invalid FIRRTL bundle field #{raw.inspect}"
            end

            # Scalarization joins the original names with an underscore.
            # Prefixing a field here would silently rename the public pin.
            raw == 'flip' || raw.match?(/\A[0-9$]/) ? "`#{raw}`" : raw
          end

          def declare_ports
            FIRRTL.check_names!(@mod.ports, "port in #{@mod.name}")
            groups = @mod.ports.group_by { |port| port.aggregate }
            @mod.ports.each do |port|
              raw = port.name.to_s
              raise ArgumentError, "Invalid width for #{@mod.name}.#{raw}" unless valid_width?(port.width)

              id = FIRRTL.sanitize(port.aggregate || raw)
              @ports[raw] = @names[raw] = port_reference(port)
              @widths[raw] = port.width
              @drivers[raw] = :input if port.direction.to_s == 'in'
              members = groups.fetch(port.aggregate) if port.aggregate
              next if members && !members.first.equal?(port)
              raise ArgumentError, "Conflicting FIRRTL port #{@mod.name}.#{id}" unless @reserved.add?(id)

              dir = port.direction.to_s == 'out' ? 'output' : 'input'
              type = members ? aggregate_type(members) : "UInt<#{port.width}>"
              @lines << "    #{dir} #{id}: #{type}"
            end
          end

          def aggregate_type(ports)
            first = ports.first
            if first.member.is_a?(Integer)
              unless ports.each_with_index.all? { |p, i| p.member == i && p.width == first.width && p.direction == first.direction }
                raise ArgumentError, "Inconsistent FIRRTL vector #{@mod.name}.#{first.aggregate}"
              end

              return "UInt<#{first.width}>[#{ports.length}]"
            end

            fields = ports.map do |port|
              flip = 'flip ' if port.direction != first.direction
              "#{flip}#{bundle_field(port.member)}: UInt<#{port.width}>"
            end
            "{ #{fields.join(', ')} }"
          end
        end
      end
    end
  end
end
