# frozen_string_literal: true

module RHDL
  module Codegen
    module CIRCT
      module Source
        module FIRRTL
          # Use CIRCT's inferred memory ports instead of guessing whether an
          # infer mport reads or writes from its name or declaration order.
          module Memory
            READ_UNDER_WRITE = {
              '#firrtl<ruwbehavior New>' => 'new',
              '#firrtl<ruwbehavior Old>' => 'old',
              '#firrtl<ruwbehavior Undefined>' => 'undefined'
            }.freeze

            private

            def memory(op)
              attrs = op[:attributes]
              name = identifier(attrs.fetch('name'))
              read, write = attrs.values_at('readLatency', 'writeLatency')
              unless [0, 1].include?(read) && write == 1
                raise ArgumentError, "Unsupported memory latencies (read #{read}, write #{write})"
              end

              remember(name, op)
              @metadata['uninitialized'] << name
              ports = op[:results].each_with_index.map do |result, i|
                type = result[:type_info]
                port = signal(type, "#{name}_#{attrs.fetch('portNames').fetch(i)}", wire: false)
                @values[result[:id]] = port
                fields = type[:fields].map { |field| field[:name] }.zip(port.children).to_h
                unless fields.keys.sort == %w[addr clk data en] || fields.keys.sort == %w[addr clk data en mask]
                  raise ArgumentError, 'Combined read/write memory port unsupported'
                end
                fields.each_value do |field|
                  raise ArgumentError, 'Aggregate memory elements unsupported' if field.aggregate?

                  @memory_fields[field.name] = true
                end
                fields
              end
              width = ports.first.fetch('data').width
              mode = READ_UNDER_WRITE.fetch(attrs.fetch('ruw'))
              info = attrs.slice('depth', 'readLatency', 'writeLatency').merge('width' => width)
              info['readUnderWrite'] = mode if read == 1
              @metadata['memories'][name] = info
              @storage << "  memory :#{name}, depth: #{attrs.fetch('depth')}, width: #{width}"
              @memories << [name, read, mode, ports]
              nil
            end

            def memory_input(port, name)
              signal = port.fetch(name)
              value = @drivers.fetch(signal.name)
              return value.name if value.name

              @wires[signal.name] = signal.width
              @memory_fields.delete(signal.name)
              signal.name
            end

            # A write-first read registers the address instead of the previous
            # data. The asynchronous read then sees the just-committed word.
            def registered_address(port, addr)
              address = port.fetch('addr')
              latched = signal(address.type, "#{address.name}_q")
              clock = @symbols.fetch(memory_input(port, 'clk'))
              enable = @drivers.fetch(port.fetch('en').name)
              @registers[latched.name] = [clock, nil, nil]
              @drivers[latched.name] = select(enable, @symbols.fetch(addr), latched, latched.type)
              @metadata['uninitialized'] << latched.name
              latched.name
            end

            def finish_memories
              @memories.each do |name, read_latency, mode, ports|
                ports.each do |port|
                  data, en = port.values_at('data', 'en')
                  addr = memory_input(port, 'addr')
                  if port.key?('mask')
                    enable = @drivers.fetch(en.name)
                    mask = @drivers.fetch(port.fetch('mask').name)
                    @drivers[en.name] = expr(en.type, "(#{enable.expr} & #{mask.expr})") unless mask.number == 1
                    @storage << "  sync_write :#{name}, clock: :#{memory_input(port, 'clk')}, " \
                                "enable: :#{memory_input(port, 'en')}, addr: :#{addr}, data: :#{memory_input(port, 'data')}"
                  elsif read_latency == 1 && mode != 'new'
                    @wires[data.name] = data.width
                    @storage << "  sync_read :#{data.name}, from: :#{name}, clock: :#{memory_input(port, 'clk')}, " \
                                "enable: :#{memory_input(port, 'en')}, addr: :#{addr}"
                  else
                    addr = registered_address(port, addr) if read_latency == 1
                    @wires[data.name] = data.width
                    @definitions[data.name] = expr(data.type, "mem_read_expr(:#{name}, #{reference(addr)}, width: #{data.width})")
                  end
                end
              end
            end
          end
        end
      end
    end
  end
end
