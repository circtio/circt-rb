# frozen_string_literal: true

module CIRCT
  module Test
    # Portable pin-level VCD. Backend-specific internal tracing remains
    # available via the normal session when supported.
    class Waves
      def initialize(destination, dut)
        @owns = !destination.respond_to?(:write)
        @pins, @last, @time = [], {}, 0
        dut.definition.ports.each do |name, port|
          port.type.each_leaf do |path, type, _|
            @pins << [[name, *path], type.width] if type.width.positive?
          end
        end
        @io = @owns ? File.open(destination, 'w') : destination
        @io.write("$timescale 1ns $end\n$scope module #{dut.definition.name} $end\n")
        @pins.each_with_index { |(path, width), i| @io.write("$var wire #{width} s#{i} #{path.join('_')} $end\n") }
        @io.write("$upscope $end\n$enddefinitions $end\n")
      end

      def capture(dut)
        @io.write("##{@time}\n")
        @time += 1
        @pins.each_with_index do |(path, width), i|
          bits = begin
            (dut.peek(path) & ((1 << width) - 1)).to_s(2).rjust(width, '0')
          rescue Typed::UnknownValue
            'x'
          end
          next if @last[i] == bits
          @last[i] = bits
          @io.write(width == 1 ? "#{bits}s#{i}\n" : "b#{bits} s#{i}\n")
        end
      end

      def close
        @io.close if @owns
      end
    end
  end
end
