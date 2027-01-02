# frozen_string_literal: true

module CIRCT
  module IP
    class Counter < CIRCT::Component
      clocked!
      parameter :modulus, default: 16
      parameter :start, default: 0
      parameter :stride, default: 1
      input :enable, bool
      output :value, uint
      output :wrap, bool

      behavior do
        n, first, delta = param(:modulus), param(:start), param(:stride)
        raise Typed::Error, 'A counter needs a positive length and nonzero stride' unless n.positive? && !delta.zero?
        last = first + (n - 1) * delta
        raise Typed::Error, 'A counter range must be non-negative' if [first, last].min.negative?
        ty = uint([1, first.bit_length, last.bit_length].max)
        state = reg(:state, ty, init: first)
        value <= state
        wrap <= enable & (state == last)
        when_(enable) do
          next_count = delta.positive? ? state.add_wrap(delta) : state - delta.abs
          state <= mux(state == last, first, next_count)
        end
      end
    end

    class ShiftRegister < CIRCT::Component
      clocked!
      parameter :type, default: uint(8)
      parameter :latency, default: 1
      parameter :init, default: nil
      input :d, -> { param(:type) }
      input :enable, bool
      output :q, -> { param(:type) }
      behavior { q <= shift_register(d, latency, enable: enable, init: init) }
    end

    # The port arrays are generated independently so a single-port SRAM
    # only exposes the controls it actually uses. The shared port's read
    # result is defined only after a read cycle.
    class SRAM < CIRCT::Component
      clocked!
      parameter :type, default: uint(8)
      parameter :depth, default: 256
      parameter :read_ports, default: 1
      parameter :write_ports, default: 1
      parameter :readwrite_ports, default: 0
      parameter :read_under_write, default: :undefined
      parameter :masked, default: false
      parameter :initial, default: nil
      parameter :port_clocks, default: false
      parameter :description, default: false

      behavior do
        counts = [read_ports, write_ports, readwrite_ports]
        unless counts.all? { |n| n.is_a?(Integer) && n >= 0 } && counts.sum.positive?
          raise Typed::Error, 'SRAM requires at least one port'
        end
        word = param(:type).resolve(self).passive
        raise Typed::Error, 'A masked SRAM needs Vec data' if masked && word.kind != :vec
        control = {address: uint(log2_up(depth)), enable: bool}
        control[:clk] = clock_type if port_clocks
        writes = control.merge(data: word)
        writes[:mask] = vec(word.length, bool) if masked
        bank = sync_read_mem(:storage, word, depth: depth, read_under_write: read_under_write, initial: initial)
        if description
          paths = bank.bank_paths
          property_object(:description, :SRAMDescription, depth: depth, width: word.width, masked: masked,
                          read: read_ports, write: write_ports, readwrite: readwrite_ports,
                          maskGranularity: masked ? word.element.width : 0,
                          hierarchy: paths.first, bankPaths: paths)
        end
        if read_ports.positive?
          io(:readers, flipped(vec(read_ports, bundle(**control, data: flipped(word))))).each do |port|
            port.data <= bank.read(port.address, enable: port.enable, clock: port_clocks ? port.clk : clock)
          end
        end
        if write_ports.positive?
          input(:writers, vec(write_ports, bundle(**writes))).each do |port|
            bank.write(port.address, port.data, enable: port.enable,
                       mask: masked ? port.mask : nil, clock: port_clocks ? port.clk : clock)
          end
        end
        if readwrite_ports.positive?
          rw = bundle(**writes, write: bool, result: flipped(word))
          io(:shared, flipped(vec(readwrite_ports, rw))).each do |port|
            port.result <= bank.read_write(port.address, port.data, enable: port.enable, write: port.write,
                                           mask: masked ? port.mask : nil, clock: port_clocks ? port.clk : clock)
          end
        end
      end
    end
  end
end
