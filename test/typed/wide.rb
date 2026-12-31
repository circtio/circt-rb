# frozen_string_literal: true

require 'circt'

class WidePins < CIRCT::TypedRawComponent
  input :unsigned_data, uint(129)
  input :signed_data, sint(65)
  output :result, uint
  output :signed_result, sint
  behavior do
    result <= unsigned_data.add_full(1)
    signed_result <= signed_data.add_full(-7)
  end
end

ENV.fetch('BACKENDS', 'ruby,interpreter,jit,compiler,arcilator,verilator').split(',').each do |backend|
  CIRCT::Test.simulate_raw(WidePins, backend: backend.to_sym) do |dut|
    mask = (1 << 129) - 1
    [mask, 0, 1 << 128, (1 << 65) + 5, 7].zip([-(1 << 64), -1, 0, 1, (1 << 64) - 1]).each do |u, s|
      dut.poke(:unsigned_data, u).poke(:signed_data, s).evaluate
      dut.expect(:result, u + 1).expect(:signed_result, s - 7)
    end
  end
  puts "Wide signed and unsigned ports round-tripped on #{backend}."
end
