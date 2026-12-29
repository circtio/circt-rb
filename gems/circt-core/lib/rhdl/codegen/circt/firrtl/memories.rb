# frozen_string_literal: true

module RHDL
  module Codegen
    module CIRCT
      module FIRRTL
        # Read ports are always combinational. A synchronous read is a register
        # sampling the old word, so enables and a separate read clock remain
        # explicit even when other readers of this memory are asynchronous.
        module Memories
          private

          Storage = Struct.new(:memory, :id, :reads, :writes, :image, keyword_init: true) do
            def rom?
              writes.empty?
            end

            def vector?
              rom? || !image.nil?
            end

            def address_width
              [(memory.depth - 1).bit_length, 1].max
            end

            def needs_bounds_check?(port)
              port.addr.width > address_width || memory.depth < (1 << address_width)
            end

            # firtool orders memory ports lexically. Keep that order equal to
            # the DSL's write priority, even when there are ten or more ports.
            def port_name(kind, index)
              count = kind == :read ? reads.size : writes.size
              return kind.to_s if count == 1

              "#{kind}#{index.to_s.rjust((count - 1).to_s.size, '0')}"
            end

            def port(kind, index)
              "#{id}.#{port_name(kind, index)}"
            end
          end
          private_constant :Storage

          def clocked_memory_read(port)
            @read_clocks ||= {}.compare_by_identity
            target = port.data.to_s
            bits = width(target)
            read = IR::MemoryRead.new(memory: port.memory, addr: port.addr, width: bits)
            @read_clocks[read] = port.clock
            if port.enable
              prior = IR::Signal.new(name: target, width: bits)
              read = IR::Mux.new(condition: port.enable, when_true: read, when_false: prior, width: bits)
            end
            IR::Process.new(name: "#{target}_read", clocked: true, clock: port.clock,
                            statements: [IR::SeqAssign.new(target: target, expr: read)])
          end

          def prepare_memories
            reads = @memory_reads.group_by { |node| node.memory.to_s }
            writes = @mod.write_ports.group_by { |port| port.memory.to_s }
            @read_data = {}.compare_by_identity
            @read_wires = {}.compare_by_identity
            @storage = @mod.memories.filter_map do |mem|
              key = mem.name.to_s
              readers = reads.delete(key) || []
              writers = writes.delete(key) || []
              next if readers.empty? && writers.empty?

              raise ArgumentError, "Invalid FIRRTL memory depth for #{key}" unless mem.depth.positive?

              # Host-backed examples can expose a large, empty ROM to HDL
              # until the caller loads a program. Only fold an immutable,
              # all-zero image. Elaboration captures any loaded words first.
              if writers.empty? && mem.depth > IR::MAX_REGISTER_ARRAY_DEPTH &&
                 Array(mem.initial_data).all? { |word| word.to_i.zero? }
                readers.each { |read| @read_data[read] = literal(0, read.width) }
                next
              end

              id = fresh(key)
              image = writers.empty? ? nil : initial_image(mem)
              if image && writers.map { |w| w.clock.to_s }.uniq.size > 1
                raise ArgumentError, "CIRCT cannot inline initial data for multi-clock memory #{key}"
              end
              Storage.new(memory: mem, id: id, reads: readers, writes: writers, image: image)
            end
            missing = reads.keys | writes.keys
            raise ArgumentError, "Undeclared FIRRTL memories: #{missing.join(', ')}" unless missing.empty?
          end

          # Writable images must be self-contained. A FIRRTL mem initializer
          # points at an external file, so retain initialized data on a vector
          # register as an inline preset. Word zero occupies the low bits.
          def initial_image(mem)
            words = Array(mem.initial_data).first(mem.depth)
            return if words.all? { |value| value.to_i.zero? }

            mask = (1 << mem.width) - 1
            words.reverse_each.map { |v| (v.to_i & mask).to_s(2).rjust(mem.width, '0') }.join.to_i(2)
          end

          def emit_memories
            @storage.each do |store|
              mem = store.memory
              if store.rom?
                @lines << "    wire #{store.id}: UInt<#{mem.width}>[#{mem.depth}]"
                # The host packs the actual lowered aggregate into a single
                # constant. Keep the array identifiable through optimization.
                annotate_attribute(store.id, "circt_rb_rom_v1_#{store.id}") if mem.depth > 1
                words = Array(mem.initial_data)
                mem.depth.times do |i|
                  @lines << "    connect #{store.id}[#{i}], #{literal(words[i], mem.width)}"
                end
              elsif store.vector?
                @lines << "    reg #{store.id}: UInt<#{mem.width}>[#{mem.depth}], #{clock(store.writes.first.clock)}"
                annotate_preset(store.id, mem.width * mem.depth, store.image)
              else
                emit_memory_ports(store)
              end
              store.reads.each_with_index do |read, i|
                data = if store.vector? || store.needs_bounds_check?(read)
                         wire = fresh(store.rom? ? '_rom_data' : '_ram_data')
                         @lines << "    wire #{wire}: UInt<#{mem.width}>"
                         @read_wires[read] = wire
                       else
                         "#{store.port(:read, i)}.data"
                       end
                @read_data[read] = resize(data, mem.width, read.width)
              end
            end
          end

          def emit_memory_ports(store)
            mem = store.memory
            @lines << "    mem #{store.id}:"
            @lines << "      data-type => UInt<#{mem.width}>"
            @lines << "      depth => #{mem.depth}"
            @lines << '      read-latency => 0'
            @lines << '      write-latency => 1'
            store.reads.each_index { |i| @lines << "      reader => #{store.port_name(:read, i)}" }
            store.writes.each_index { |i| @lines << "      writer => #{store.port_name(:write, i)}" }
            @lines << '      read-under-write => old'
          end

          def memory_read(node)
            @read_data.fetch(node)
          end

          def memory_address(store, port)
            bits = store.address_width
            source_bits = [port.addr.width, bits].max
            full = resized(port.addr, source_bits)
            addr = resize(full, source_bits, bits)
            return [addr, nil] unless store.needs_bounds_check?(port)

            # firtool pads a non-power-of-two vector by repeating word 0.
            # Test the original address before slicing off the upper bits.
            valid = fresh('_addr_valid')
            @lines << "    node #{valid} = lt(#{full}, #{literal(store.memory.depth, source_bits)})"
            safe = store.memory.depth == 1 ? literal(0, bits) : "mux(#{valid}, #{addr}, #{literal(0, bits)})"
            [safe, valid]
          end

          def read_clock(store, read)
            return @read_clocks[read] if @read_clocks&.key?(read)

            match = store.writes.find do |writer|
              writer.addr.equal?(read.addr) ||
                (writer.addr.is_a?(IR::Signal) && read.addr.is_a?(IR::Signal) &&
                 writer.addr.name.to_s == read.addr.name.to_s)
            end
            (match || store.writes.first).clock
          end

          # All memory outputs are declared before any input expression is
          # emitted. A write port may consume another memory or its own read.
          def emit_memory_writes
            @storage.each do |store|
              store.reads.each_with_index do |read, i|
                addr, valid = memory_address(store, read)
                if store.vector?
                  data = "#{store.id}[#{addr}]"
                else
                  port = store.port(:read, i)
                  @lines << "    connect #{port}.clk, #{clock(read_clock(store, read))}"
                  @lines << "    connect #{port}.en, UInt<1>(1)"
                  @lines << "    connect #{port}.addr, #{addr}"
                  data = "#{port}.data"
                end
                next unless @read_wires.key?(read)

                data = "mux(#{valid}, #{data}, #{literal(0, store.memory.width)})" if valid
                @lines << "    connect #{@read_wires.fetch(read)}, #{data}"
              end
              store.writes.each_with_index do |write, i|
                addr, valid = memory_address(store, write)
                data = resized(write.data, store.memory.width)
                enable = resized(write.enable, 1)
                enable = "and(#{valid}, #{enable})" if valid
                if store.vector?
                  @lines << "    when #{enable}:"
                  @lines << "      connect #{store.id}[#{addr}], #{data}"
                else
                  port = store.port(:write, i)
                  @lines << "    connect #{port}.clk, #{clock(write.clock)}"
                  @lines << "    connect #{port}.en, #{enable}"
                  @lines << "    connect #{port}.addr, #{addr}"
                  @lines << "    connect #{port}.mask, UInt<1>(1)"
                  @lines << "    connect #{port}.data, #{data}"
                end
              end
            end
          end
        end
      end
    end
  end
end
