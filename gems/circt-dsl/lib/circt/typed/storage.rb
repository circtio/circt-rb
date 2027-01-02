# frozen_string_literal: true

module CIRCT
  module Typed
    class Definition
      # A declared memory and one created inside a generation block use the
      # same banks and operations. Keep only the IDs for direct host access.
      attr_reader :storage_ids

      def declare_storage
        @storage_ids, @storage, @storage_clocks = {}, {}, {}
        @writers = klass._memory_ports.select { |port| port.kind == :write }.group_by(&:memory)
        klass._memories.each do |name, bank|
          storage_at(bank.element.loc) do
            type = bank.element.resolve(self)
            depth = bank.depth.is_a?(Symbol) ? param(bank.depth) : bank.depth
            unless depth.is_a?(Integer) && depth.between?(1, 0xffff_ffff) && type.integer? && type.width&.positive?
              raise Error, "Invalid dimensions for memory #{name}"
            end
            initial = storage_image(name, bank, depth, type)
            @storage[name] = memory(name, type, depth: depth, initial: initial)
            @storage_ids[name] = self[name].id
          end
        end
      end

      def connect_storage
        klass._memory_ports.each do |port|
          storage_at(port.loc) do
            bank = storage_bank(port.memory)
            addr = self[port.addr]
            enable = storage_enable(port.enable)
            if port.kind == :write
              raise Error, "Read-only memory #{port.memory}" if klass._memories.fetch(port.memory).readonly
              if address_guard?(bank, addr)
                valid = valid_address(bank, addr)
                enable &= valid
                addr = mux(valid, addr, 0)
              end
              bank.write(addr, self[port.data].resize(bank.type.width), enable: enable, clock: storage_clock(port.clock))
            else
              data = storage_read(bank, addr, port.clock)
              out = self[port.data]
              if port.clock
                # A synchronous read samples pre-edge data and holds the last
                # sample while disabled, unlike an invalidated read port.
                q = reg(unique("read_#{port.data}"), bank.type, clock: storage_clock(port.clock))
                @state_registers[port.data] = q
                connect(q, port.enable ? mux(enable, data, q) : data)
                connect(out, q)
              else
                connect(out, port.enable ? mux(enable, data, 0) : data)
              end
            end
          end
        end
        klass._lookup_tables.each_value do |table|
          storage_at(table.origin) { connect_table(table) }
        end
      end

      def mem_read_expr(name, address, width: 8)
        addr = address.is_a?(Symbol) ? self[address] : coerce_value(address)
        storage_read(storage_bank(name), addr).resize(width)
      end

      private

      def storage_at(loc)
        previous, @current_origin = @current_origin, loc
        yield
      rescue Error => e
        raise if !loc || e.message.include?(loc.join(':'))
        raise e.class, "#{e.message} at #{loc.join(':')}", e.backtrace
      ensure
        @current_origin = previous
      end

      def storage_bank(name)
        @storage.fetch(name) { raise Error, "Undeclared memory #{name}" }
      end

      def storage_image(name, bank, depth, type)
        initial = bank.initial
        contents = params[:contents] if klass._memories.size == 1 && params[:contents].is_a?(Array)
        image = @memory_data[name]
        if image
          # A zero-filled interpreter allocation alone does not specify
          # power-on bits. An explicit zero image still does.
          return if Array(initial).empty? && Array(contents).empty? && image.none? { |word| word.to_i != 0 }
          initial = image
        elsif contents && !contents.empty?
          initial = (initial || []).dup
          initial[0, contents.size] = contents
        end
        return if initial.nil? || initial.empty?

        Array.new(depth) { |index| type.cast(initial[index].to_i) }
      end

      def storage_clock(pin)
        @storage_clocks[pin] ||= if pin
                                   clk = self[pin]
                                   clk.type.kind == :clock ? clk : clk.as_clock
                                 else
                                   lit(false).as_clock
                                 end
      end

      def storage_enable(expr)
        case expr
        when nil then lit(true)
        when Symbol then self[expr].bits(0, 0)
        when Integer then lit(expr & 1, width: 1)
        when Array
          lhs, op, rhs = expr
          raise Error, "Invalid memory enable #{expr.inspect}" unless expr.size == 3 && %i[& | ^].include?(op)
          storage_enable(lhs).public_send(op, storage_enable(rhs))
        else raise Error, "Invalid memory enable #{expr.inspect}"
        end
      end

      def address_guard?(bank, addr)
        addr.width >= bank.depth.bit_length
      end

      def valid_address(bank, addr)
        addr < lit(bank.depth, width: addr.width)
      end

      def storage_read(bank, addr, clock = nil)
        # A physical RAM read port carries its clock even when a separate
        # register samples the data. For combinational reads use the writer
        # at the same address, then the first writer, or tie low for ROM.
        if !clock && (writers = @writers[bank.name])
          match = writers.find { |port| self[port.addr].id == addr.id }
          clock = (match || writers.first).clock
        end
        # Keep the physical address in range even for an ignored read. The
        # validity test must precede narrowing to the RAM index width.
        valid = valid_address(bank, addr) if address_guard?(bank, addr)
        data = bank.read(valid ? mux(valid, addr, 0) : addr, clock: storage_clock(clock))
        valid ? mux(valid, data, 0) : data
      end

      def connect_table(table)
        selector = self[table.input_signal]
        table.outputs.each_key do |key|
          output = self[key]
          default = table.default_values.fetch(key, 0)
          fallback = lit(output.type.cast(default), type: output.type)
          values = table.entries.filter_map do |tag, words|
            next unless tag.between?(0, (1 << selector.width) - 1)
            word = words.fetch(key, default)
            [tag, lit(output.type.cast(word), type: output.type)] unless word == default
          end
          connect(output, mux_lookup(selector, fallback, values))
        end
      end
    end
  end
end
