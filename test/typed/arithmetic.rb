# frozen_string_literal: true

require 'circt/dsl'

class Widths < CIRCT::TypedRawComponent
  parameter :bits, default: 8
  input :a, uint(:bits)
  input :b, uint(:bits)
  output :wrapped, uint
  output :full, uint
  behavior do
    wrapped <= a + b
    full <= a.add_full(b)
  end
end

[1, 3, 8, 17, 65, 129].each do |bits|
  dut = Widths.new(bits: bits)
  raise 'incorrect inferred width' unless dut.port_width(:wrapped) == bits && dut.port_width(:full) == bits + 1
  mask = (1 << bits) - 1
  [0, 1, mask].product([0, 1, mask]).each do |a, b|
    dut.poke(:a, a)
    dut.poke(:b, b)
    dut.expect(:wrapped, (a + b) & mask)
    dut.expect(:full, a + b)
  end
end
raise 'loaded native dependency in reference mode' if ENV['RHDL_MINIMAL_RUNTIME'] == '1' && (defined?(Fiddle) || defined?(CIRCT::NativeCore))
puts 'Checked typed widths and arithmetic through 129 bits.'
