# frozen_string_literal: true

ENV['BACKENDS'] ? require('circt') : require('circt/dsl')

class Inference < CIRCT::TypedComponent
  input :a, uint(3)
  input :b, uint(11)
  input :pick, bool
  output :lanes, vec(2, bundle(data: uint, fixed: uint(2)))
  output :shifted, uint
  output :prev, uint
  output :delayed, uint
  output :zero_length, uint(0)
  behavior do
    temp = wire(:temp, uint)
    w = reg(:w, uint, init: 0)
    prev <= w
    w <= b
    delayed <= temp
    temp <= a
    shifted <= temp << 1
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
  expected.each { |pin, width| raise "#{pin} width #{dut.port_width(pin)} != #{width}" unless dut.port_width(pin) == width }
  dut.reset
  dut.poke(:a, 7).poke(:b, 2046).poke(:pick, 0).evaluate
  dut.expect(:shifted, 14).expect(:delayed, 7).expect(:prev, 0).expect(:zero_length, 0)
  dut.expect(:lanes, [{data: 7, fixed: 2}, {data: 2046, fixed: 3}])
  dut.poke(:pick, 1).step
  dut.expect(:shifted, 4092).expect(:delayed, 2046).expect(:prev, 2046)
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
