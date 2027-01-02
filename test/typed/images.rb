# frozen_string_literal: true

require 'tmpdir'
ENV['BACKENDS'] ? require('circt') : require('circt/components')

class ImageBoard < CIRCT::Component
  clocked!
  parameter :image, default: [0x0001, 0xcdef, 0x2345, 0xffee]
  parameter :signs, default: [-1, 0, -8, 7]
  input :address, uint(2)
  input :write_enable, bool
  input :data, vec(2, uint(8))
  input :mask, vec(2, bool)
  output :rom, sint(4)
  output :packet, bundle(tag: uint(3), payload: mixed_vec(sint(4), uint(9)))
  output :prior, uint(16)
  output :forwarded, uint(16)

  behavior do
    rom <= memory(:sign_rom, sint(4), depth: 4, initial: signs)[address]
    packet <= memory(:records, packet.type, depth: 4, initial: image)[address]
    {prior: :old, forwarded: :new}.each do |out, mode|
      ram = sync_read_mem(:"ram_#{out}", vec(2, uint(8)), depth: 4, read_under_write: mode, initial: image)
      self[out] <= ram.read(address).as_uint
      ram.write(address, data, enable: write_enable, mask: mask)
    end
  end
end

module ImageTests
  extend CIRCT::Typed::Types

  def self.invalid(message)
    yield
    raise "Expected error matching #{message}"
  rescue CIRCT::Typed::Error => e
    raise unless message.match?(e.message)
  end

  def self.exercise(dut)
    causes = dut.unknown_startup.map { |row| row[:cause] }
    raise "Unexpected startup report #{causes}" unless causes == [:synchronous_read] * 4
    dut.poke(:write_enable, 0)
    [0x0001, 0xcdef, 0x2345, 0xffee].each_with_index do |value, index|
      dut.poke(:address, index).evaluate.expect(:rom, [-1, 0, -8, 7][index])
      dut.expect(:packet, {tag: value >> 13, payload: [sint(4).cast(value), (value >> 4) & 511]})
      dut.step.expect(:prior, value).expect(:forwarded, value)
    end
    dut.poke(:address, 1).poke(:data, [7, 21]).poke(:mask, [1, 0]).poke(:write_enable, 1)
    dut.step.expect(:prior, 0xcdef).expect(:forwarded, 0xcd07)
    dut.poke(:write_enable, 0).reset
    dut.step.expect(:prior, 0xcd07).expect(:forwarded, 0xcd07)
  end

  def self.run
    params = Dir.mktmpdir do |dir|
      hex = File.join(dir, 'values.hex')
      bin = File.join(dir, 'signs.bin')
      File.write(hex, "0001 cd_ef // words\n@3 FFEE /* skip */ @2 2345\n")
      File.write(bin, "1111 0000 1000 0111\n")
      result = {image: hex_file(hex), signs: binary_file(bin)}
      %w[x3 1z 10002].each do |bad|
        File.write(bin, bad)
        invalid(/two-state/) { binary_file(bin) }
      end
      File.write(hex, '1 @2 3 4')
      invalid(/missing address/) { ImageBoard.elaborate(image: hex_file(hex)) }
      File.write(hex, '1 @0 3')
      invalid(/duplicate address/) { hex_file(hex) }
      result
    end
    invalid(/4 words/) { ImageBoard.elaborate(signs: [1, 2]) }
    invalid(/does not fit/) { ImageBoard.elaborate(image: [0, 1, 2, 65536]) }
    invalid(/does not fit/) { ImageBoard.elaborate(signs: [-1, -9, -8, 7]) }
    exercise(ImageBoard.new)
    return exercise(ImageBoard.new(**params)) unless ENV['BACKENDS']

    backends = ENV.fetch('BACKENDS').split(',').map(&:to_sym)
    backends.each do |engine|
      CIRCT::Test.simulate_raw(ImageBoard, backend: engine, parameters: params) { |dut| exercise(dut) }
      CIRCT::Test.simulate(CIRCT::IP::SRAM, backend: engine, parameters: {
        depth: 4, type: sint(4), initial: params[:signs], write_ports: 0
      }) do |dut|
        dut.poke([:readers, 0, :enable], 1).poke([:readers, 0, :address], 2).step.expect([:readers, 0, :data], -8)
      end
      puts "Checked embedded ROM and writable SRAM images on #{engine}."
    end
    return unless backends.include?(:interpreter)

    fir = ImageBoard.export(:firrtl, parameters: params)
    raise 'Leaked an image path' if fir.include?('values.hex') || fir.include?('signs.bin')
    design = CIRCT.compile(fir, frontend: :firrtl)
    CIRCT::Session.open(design, backend: :interpreter) do |dut|
      dut.poke(:address, 1).poke(:write_enable, 0).poke(:clock, 0).evaluate
      dut.poke(:clock, 1).commit.evaluate.expect(:prior, 0xcdef)
    end
    sv = ImageBoard.to_verilog(parameters: params)
    # Each byte lane packs four addresses, with address zero at the low end.
    # Check both copies of the complete image without depending on signal names.
    lanes = sv.scan(/=\s*32'h([0-9a-f_]+)\s*;/i).flatten.map(&:hex)
    expected = [0xee45ef01, 0xff23cd00] * 2
    raise "Wrong SystemVerilog RAM presets: #{lanes.inspect}" unless lanes.sort == expected.sort
  end
end

ImageTests.run
