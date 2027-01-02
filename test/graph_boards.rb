# frozen_string_literal: true

# Run against the sibling examples checkout and either the source or the
# installed SDK. Board helper methods must still see the simulator's state.
require 'circt/graph_interpreter'

def board(gem, source)
  require File.expand_path("../../circt-rb-examples/gems/circt-#{gem}/lib/circt/examples/#{gem}/#{source}", __dir__)
end

board('riscv', 'hdl/cpu')
board('riscv', 'hdl/pipeline/cpu')
board('riscv', 'hdl/uart')
board('riscv', 'utilities/assembler')
board('gameboy', 'hdl/gameboy')
board('cpu8', 'hdl/cpu/cpu')
board('mos6502', 'hdl/harness')
board('apple2', 'hdl/apple2')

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

def check_backend(component, expected)
  raise "#{component.name} ran on #{component.backend}, expected #{expected}" unless component.backend == expected
  component.subcomponents.each_value { |child| check_backend(child, expected) }
end

def pins(dut)
  dut.outputs.keys.to_h { |name| [name, dut.peek(name)] }
end

# Exercise the default choice end to end, including all elaborated children.
# Check each program's actual result even when both engines agree.
def compare_program(klass)
  reference, native = %i[ruby graph].map do |backend|
    dut = backend == :graph ? klass.new : klass.new(backend: :ruby)
    check_backend(dut, backend)
    yield dut
  ensure
    dut&.close
  end
  raise "#{klass} sample count changed" unless reference.size == native.size
  unless reference == native
    index = reference.each_index.find { |i| reference[i] != native[i] }
    raise "#{klass} diverged at sample #{index}: ruby=#{reference[index]} graph=#{native[index]}"
  end
  puts "Compared #{klass} on Rust and Ruby (#{native.length} samples)."
end

# Compare every CPU8 pin on both halves of the clock. The short program
# loads 42 and halts. Check the result independently of the reference.
compare_program(RHDL::HDL::CPU::CPU) do |cpu|
  program = [0xa0, 0x2a, 0xf0]
  trace = 15.times.flat_map do |cycle|
    cpu.drive(rst: cycle < 2 ? 1 : 0, mem_data_in: program.fetch(cpu.get_output(:mem_addr), 0))
    [0, 1].map { |clk| pins(cpu.poke(:clk, clk).commit) }
  end
  cpu.expect(:halted, 1).expect(:acc_out, 42)
  trace
end

# The existing MOS6502 harness combines CPU pins with a Ruby peripheral.
# LDA #42, STA $2000, INX and NOP exercise both sides of that boundary.
mos = RHDL::Examples::MOS6502
compare_program(mos::CPU) do |cpu|
  board = mos::Harness.new(cpu: cpu)
  board.load_program([0xa9, 0x2a, 0x8d, 0x00, 0x20, 0xe8, 0xea])
  trace = 4.times.map do
    board.step
    [board.pc, board.a, board.x, board.read_mem(0x2000), board.clock_count]
  end
  expected = [[0x8002, 42, 0, 0, 11], [0x8005, 42, 0, 42, 16], [0x8006, 42, 1, 42, 19], [0x8007, 42, 1, 42, 22]]
  raise "MOS6502 #{cpu.backend} trace: #{trace}" unless trace == expected
  trace
end

# Load a wide literal, increment twice through a backwards branch, then
# read back the high half of the stored word. Both cores use the same pins.
[rv::CPU, rv::Pipeline::CPU].each do |klass|
  compare_program(klass) do |cpu|
    asm = rv::Assembler
    program = [*asm.li(10, 0x1234fffe), asm.li(5, 2), asm.addi(10, 10, 1),
               asm.addi(5, 5, -1), asm.bne(5, 0, -8), asm.sw(10, 0, 0x48),
               asm.lhu(11, 0, 0x4a), asm.j(0)]
    cpu.poke(:rst, 1)
    pulse(cpu)
    cpu.poke(:rst, 0).evaluate
    writes = []
    trace = 30.times.flat_map do
      word = program.fetch(cpu.peek(:inst_addr) >> 2, asm.nop)
      cpu.drive(clk: 0, inst_data: word, data_rdata: 0).commit
      if cpu.peek(:data_re) == 1
        cpu.expect(:data_addr, 0x4a).expect(:data_funct3, 5)
        cpu.poke(:data_rdata, writes.last >> 16).evaluate
      end
      if cpu.peek(:data_we) == 1
        cpu.expect(:data_addr, 0x48).expect(:data_funct3, 2)
        writes << cpu.peek(:data_wdata)
      end
      [pins(cpu), pins(cpu.poke(:clk, 1).commit)]
    end
    raise "Unexpected stores: #{writes}" unless writes == [0x12350000]
    cpu.expect(:debug_x10, 0x12350000).expect(:debug_x11, 0x1235)
    raise 'Stale register file' unless cpu.read_reg(11) == 0x1235
    cpu.write_reg(5, 0xcafef00d)
    cpu.poke(:debug_reg_addr, 5).evaluate.expect(:debug_reg_data, 0xcafef00d)
    trace
  end
end

# SM83 test boot ROM: LD A,42 / LD B,3 / ADD A,B / INC B / HALT.
compare_program(RHDL::Examples::GameBoy::Gameboy) do |gb|
  rom = [0x3e, 42, 0x06, 3, 0x80, 0x04, 0x76]
  gb.drive(speedup: 1, joystick: 0xff)
  trace = 44.times.flat_map do |cycle|
    gb.poke(:reset, cycle < 8 ? 1 : 0)
    [0, 1].map do |level|
      gb.poke(:boot_rom_do, rom.fetch(gb.peek(:boot_rom_addr), 0))
      pins(gb.poke(:clk_sys, level).commit)
    end
  end
  gb.expect(:debug_acc, 45).expect(:debug_b, 4).expect(:debug_halt_n, 0)
  trace
end

# Apple II reset vector at $FFFC points to LDA #42 / STA $2000 / INX / JMP $D006.
# The CPU and video logic share the bus. Supply data after the falling edge.
compare_program(RHDL::Examples::Apple2::Apple2) do |apple|
  memory = Array.new(65536, 0)
  memory[0xfffc, 2] = [0x00, 0xd0]
  memory[0xd000, 9] = [0xa9, 42, 0x8d, 0, 0x20, 0xe8, 0x4c, 6, 0xd0]
  apple.drive(ps2_clk: 1, ps2_data: 1)
  trace = 300.times.flat_map do |cycle|
    apple.drive(reset: cycle < 14 ? 1 : 0, clk_14m: 0).commit
    low = pins(apple)
    apple.drive(ram_do: memory.fetch(low[:ram_addr]), clk_14m: 1).commit
    high = pins(apple)
    memory[high[:ram_addr]] = high[:d] if high[:ram_we] == 1
    [low, high]
  end
  apple.expect(:a_debug, 42).expect(:x_debug, 1)
  raise 'Apple II did not store to RAM' unless memory[0x2000] == 42
  trace
end

abort 'Board tests loaded a compiler' if defined?(CIRCT::Compiler) || defined?(CIRCT::Session)
