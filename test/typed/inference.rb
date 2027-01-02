# frozen_string_literal: true

ENV['BACKENDS'] ? require('circt') : require('circt/dsl')

class Inference < CIRCT::Component
  clocked!
  input :a, uint(3)
  input :b, uint(11)
  input :pick, bool
  output :lanes, vec(2, bundle(data: uint, fixed: uint(2)))
  output :shifted, uint
  output :prev, uint
  output :delayed, uint
  output :zero_length, uint(0)
  output :early_sum, uint
  output :early_wide, uint
  output :early_product, sint
  output :early_cat, uint
  output :early_shift, uint
  output :early_select, uint
  output :early_slice, uint
  behavior do
    temp = wire(:temp, uint)
    early_sum <= temp.add_wrap(a)
    early_wide <= temp.add_full(a)
    early_product <= temp * a.as_sint
    early_cat <= cat(temp, a)
    early_shift <= temp.shift_left_full(a).shift_right_narrow(1)
    early_select <= mux(pick, temp, a)
    early_slice <= temp.bits(9, 5)
    w = reg(:w, uint, init: 0)
    prev <= w
    w <= b
    delayed <= temp
    temp <= a
    shifted <= temp.shift_left_full(1)
    when_(pick) { temp <= b }
    lanes[0].data <= a
    lanes[1].data <= b
    lanes[0].fixed <= b
    lanes[1].fixed <= a
    zero_length <= a.tail(3)
  end
end

def check_inference(dut)
  expected = {lanes: 26, prev: 11, shifted: 12, delayed: 11, zero_length: 0}
  expected.merge!(early_sum: 11, early_wide: 12, early_product: 14, early_cat: 14,
                  early_shift: 17, early_select: 11, early_slice: 5)
  expected.each { |pin, width| raise "#{pin} width #{dut.port_width(pin)} != #{width}" unless dut.port_width(pin) == width }
  dut.reset
  dut.poke(:a, 7).poke(:b, 2046).poke(:pick, 0).evaluate
  dut.expect(:shifted, 14).expect(:delayed, 7).expect(:prev, 0).expect(:zero_length, 0)
  dut.expect(:lanes, [{data: 7, fixed: 2}, {data: 2046, fixed: 3}])
  dut.poke(:pick, 1).step
  dut.expect(:shifted, 4092).expect(:delayed, 2046).expect(:prev, 2046)
  dut.expect(:early_sum, 5).expect(:early_wide, 2053).expect(:early_product, -2046)
  dut.expect(:early_shift, 2046 << 6).expect(:early_cat, (2046 << 3) | 7)
  dut.expect(:early_select, 2046).expect(:early_slice, 31)
end

if ENV['BACKENDS']
  ENV.fetch('BACKENDS').split(',').each do |name|
    CIRCT::Test.simulate_raw(Inference, backend: name.to_sym) { |dut| check_inference(dut) }
    puts "Checked partial and aggregate width inference on #{name}."
  end
else
  check_inference(Inference.new)
  puts 'Checked partial and aggregate width inference in Ruby.'
end
