# frozen_string_literal: true

# Run against the sibling examples checkout and either the source or the
# installed SDK. Board helper methods must still see the simulator's state.
require 'circt/graph_interpreter'

def board(gem, source)
  require File.expand_path("../../circt-rb-examples/gems/circt-#{gem}/lib/circt/examples/#{gem}/hdl/#{source}", __dir__)
end

board('riscv', 'register_file')
board('riscv', 'csr_file')
board('riscv', 'uart')
board('gameboy', 'memory/spram')
board('cpu8', 'cpu/cpu')
board('mos6502', 'harness')

def pulse(component, clock = :clk)
  [0, 1].each do |level|
    component.set_input(clock, level)
    component.propagate
  end
end

rv = RHDL::Examples::RISCV
regs = rv::RegisterFile.new
regs.drive(rs1_addr: 5, rd_addr: 5, rd_data: 0xabcd, rd_we: 1)
pulse(regs)
raise 'Direct register file ignored its host callback' unless regs.get_output(:rs1_data) == 0xabcd
raise unless regs.backend == :ruby && regs.read_reg(5) == regs.peek(:rs1_data)

csrs = rv::CSRFile.new
csrs.drive(read_addr: 0x340, write_addr: 0x340, write_data: 37, write_we: 1)
pulse(csrs)
raise 'CSR lost read-before-write' unless csrs.get_output(:read_data).zero? && csrs.read_csr(0x340) == 37
csrs.propagate
raise 'Direct CSR file ignored its host callback' unless csrs.backend == :ruby && csrs.peek(:read_data) == 37
raise unless rv::Uart.new.backend == :ruby

# The same synthesizable declarations are valid graph components. Do not
# call a peripheral's custom Ruby propagate from an elaborated hierarchy.
rv::RegisterFile.elaborate.simulate do |model|
  raise unless model.backend == :graph
  model.drive(rs1_addr: 5, rd_addr: 5, rd_data: 0xabcd, rd_we: 1)
  model.poke(:clk, 1).commit.expect(:rs1_data, 0xabcd)
end

ram = RHDL::Examples::GameBoy::SPRAM.new
raise unless ram.backend == :graph
words = ram.memory_array
raise unless words.is_a?(Array) && words.size == 8192
ram.write_mem(11, 0x1aa)
raise unless words[11] == 0xaa
words[11] = 0x55
raise unless ram.read_mem(11) == 0x55
ram.drive(address: 11, wren: 1, data_in: 0xff)
pulse(ram, :clock)
raise unless ram.get_output(:data_out) == 0x55 && words[11] == 0xff
ram.close
puts 'Verified RISC-V host callbacks, portable registers and live Game Boy RAM.'

# Compare every CPU8 pin on both halves of the clock. The short program
# loads 42 and halts. Check the result independently of the reference.
cpu8 = RHDL::HDL::CPU::CPU
program = [0xa0, 0x2a, 0xf0]
traces = %i[ruby graph].map do |backend|
  cpu = cpu8.new(backend: backend)
  15.times.flat_map do |cycle|
    cpu.drive(rst: cycle < 2 ? 1 : 0, mem_data_in: program.fetch(cpu.get_output(:mem_addr), 0))
    [0, 1].map do |clk|
      cpu.poke(:clk, clk).commit
      cpu.outputs.keys.to_h { |pin| [pin, cpu.get_output(pin)] }
    end
  end
ensure
  cpu&.close
end
raise 'CPU8 pin trace diverged' unless traces.first == traces.last
raise 'CPU8 program did not halt with 42' unless traces.last.last.slice(:halted, :acc_out) == {halted: 1, acc_out: 42}

# The existing MOS6502 harness combines CPU pins with a Ruby peripheral.
# LDA #42, STA $2000, INX and NOP exercise both sides of that boundary.
mos = RHDL::Examples::MOS6502
%i[ruby graph].each do |backend|
  cpu = mos::CPU.new(backend: backend)
  board = mos::Harness.new(cpu: cpu)
  board.load_program([0xa9, 0x2a, 0x8d, 0x00, 0x20, 0xe8, 0xea])
  trace = 4.times.map do
    board.step
    [board.pc, board.a, board.x, board.read_mem(0x2000), board.clock_count]
  end
  expected = [[0x8002, 42, 0, 0, 11], [0x8005, 42, 0, 42, 16], [0x8006, 42, 1, 42, 19], [0x8007, 42, 1, 42, 22]]
  raise "MOS6502 #{backend} trace: #{trace}" unless trace == expected
ensure
  cpu&.close
end
puts 'Compared CPU8 and MOS6502 program traces with both interactive interpreters.'
