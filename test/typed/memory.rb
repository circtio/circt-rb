# frozen_string_literal: true

ENV['BACKENDS'] ? require('circt') : require('circt/dsl')

class MemoryPorts < CIRCT::TypedComponent
  input :address, uint(3)
  input :target, uint(3)
  input :data, vec(2, uint(8))
  input :mask, vec(2, bool)
  input :enable, bool
  input :write_enable, bool
  output :async_data, uint(16)
  output :old_data, uint(16)
  output :new_data, uint(16)
  output :sync_data, uint(16)

  behavior do
    {async_data: nil, old_data: :old, new_data: :new, sync_data: :undefined}.each do |key, mode|
      ram = memory(:"ram_#{key}", vec(2, uint(8)), depth: 8, sync: !mode.nil?, read_under_write: mode || :undefined)
      self[key] <= ram.read(address, enable: enable).as_uint
      when_(write_enable) { ram.write(target, data, mask: mask) }
    end
  end
end

def check_ports(dut)
  if dut.backend == :ruby
    begin
      dut.peek(:sync_data)
      raise 'Read an unwritten word'
    rescue CIRCT::Typed::UnknownValue
      # SyncReadMem is undefined before its first successful read.
    end
  end
  dut.poke(:write_enable, 1).poke(:enable, 0).poke(:mask, [1, 1])
  8.times { |i| dut.poke(:target, i).poke(:data, [i, i + 8]).step }
  dut.poke(:address, 2).poke(:enable, 1).poke(:write_enable, 0).step
  %i[old_data new_data async_data sync_data].each { |pin| dut.expect(pin, 0x0a02) }
  dut.poke(:target, 2).poke(:data, [39, 48]).poke(:mask, [1, 0]).poke(:write_enable, 1).step
  dut.expect(:old_data, 0x0a02).expect(:new_data, 0x0a27).expect(:async_data, 0x0a27)
  if dut.backend == :ruby
    begin
      dut.peek(:sync_data)
      raise 'Undefined read-under-write was treated as a specified value'
    rescue CIRCT::Typed::UnknownValue
    end
  end
  dut.poke(:mask, [0, 1]).step
  dut.expect(:old_data, 0x0a27).expect(:new_data, 0x3027)
  dut.poke(:write_enable, 0).step
  %i[old_data new_data async_data sync_data].each { |pin| dut.expect(pin, 0x3027) }
  dut.poke(:address, 7).evaluate
  dut.expect(:async_data, 0x0f07).expect(:sync_data, 0x3027)
end

if ENV['BACKENDS']
  ENV.fetch('BACKENDS').split(',').each do |name|
    CIRCT::Test.simulate_raw(MemoryPorts, backend: name.to_sym) { |dut| check_ports(dut) }
    puts "Checked masked memory, read latency and collision modes on #{name}."
  end
else
  check_ports(MemoryPorts.new)
  puts 'Checked masked memory, read latency and collision modes in Ruby.'
end
