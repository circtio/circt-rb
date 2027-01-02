# frozen_string_literal: true

# Exercise the reference interpreter in both Ruby and the web terminal.
require 'circt/sim/ruby'

class Lanes < CIRCT::Component
  parameter :lanes, default: 2
  input :valid
  input_vec :channel, count: 2
  output_vec :data, count: :lanes
end

[1, 3, 2].each do |count|
  dut = Lanes.new(lanes: count)
  raise 'Lost scalar or fixed vector ports' unless dut.inputs.keys == %i[valid channel_0 channel_1]
  raise 'Wrong vector length' unless dut.outputs.keys == Array.new(count) { |i| :"data_#{i}" }
end
