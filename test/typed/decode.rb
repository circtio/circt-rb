# frozen_string_literal: true

ENV['BACKENDS'] ? require('circt') : require('circt/dsl')

module DecodeTest
  extend CIRCT::Typed::Types
  class Decode < CIRCT::Component
    input :addr, uint(4)
    input :d, uint(5)
    output :decoded, uint(3)
    output :hit, bool
    output :one, uint(5)
    output :binary, uint(5)
    output :chain, uint(5)
    output :range_data, uint(5)
    output :range_flag, bool
    output :total, uint
    output :rotated, uint(5)
    output :grey, uint(5)
    output :original, uint(5)
    output :found, bool
    output :last, uint(2)
    output :tally, uint(2)

    behavior do
      decoded <= pla(addr, { '1???' => '1?0', '??1?' => '011', '???1' => '0?1' }, invert: '010')
      members = bit_set(2..8, '11?0', width: 4) - bit_pat('010?')
      hit <= members.matches?(addr)
      index = sparse_vec(11, {0 => d, 4 => ~d, 9 => d.add_wrap(1)}, default: 11, out_of_bounds: :first)
      one <= index.read(addr, lookup: :one_hot)
      binary <= index[addr]
      chain <= index.read(addr, lookup: :if_else)
      data, selected = list_lookup(addr, [0, false], [[members, [d, true]], [bit_pat('1???'), [1, false]]])
      range_data <= data
      range_flag <= selected
      sum, carry = sum_carry(d, addr, 1, d, bits: [addr[0]])
      total <= sum.add_wrap(carry)
      rotated <= d.rotate_left(addr)
      grey <= binary_to_gray(d)
      original <= gray_to_binary(grey)
      v = vec_init(d, addr, 8)
      found <= v.contains(8)
      last <= v.last_index_where { |x| x == 8 }
      tally <= v.count { |x| x == 8 }
    end
  end

  def self.sets
    a = bit_set('0???', '1?01')
    b = bit_set('??0?', '1?1?')
    raise 'Pattern mask' unless bit_pat('b0_01?').mask == 14
    raise 'Unexpected interval expansion' unless bit_set(0...4096, width: 16).terms.length == 1
    raise 'Set relationships' unless a.covers?(a & b) && a.overlaps?(b) && !a.overlaps?(b - a)
    16.times do |n|
      x = n < 8 || (n & 3) == 1
      y = (n & 2).zero? || n >= 8
      [[a | b, x || y], [a & b, x && y], [a - b, x && !y], [~a, !x]].each do |set, match|
        raise "Wrong membership at #{n}" unless set.matches?(n) == match
      end
    end
  end

  def self.run(dut)
    16.times do |address|
      [0, 1, 8, 19, 31].each do |d|
        dut.poke(:d, d).poke(:addr, address).evaluate
        expected = ((address >= 8 ? 4 : 0) | (address[1] == 1 ? 3 : 0) | address[0]) ^ 2
        hit = [2, 3, 6, 7, 8, 12, 14].include?(address)
        dut.expect(:decoded, expected).expect(:hit, hit)
        word = {0 => d, 4 => 31 - d, 9 => (d + 1) & 31}.fetch(address, address >= 11 ? d : 11)
        %i[one binary chain].each { |port| dut.expect(port, word) }
        dut.expect(:range_data, hit ? d : (address >= 8 ? 1 : 0)).expect(:range_flag, hit)
        dut.expect(:total, d * 2 + address + 1 + address[0])
        n = address % 5
        dut.expect(:rotated, ((d << n) | (d >> (5 - n))) & 31)
        dut.expect(:grey, d ^ (d >> 1)).expect(:original, d)
        dut.expect(:found, true).expect(:last, 2).expect(:tally, [d, address, 8].count(8))
      end
    end
    puts "Checked patterns, sparse and priority lookup, PLA, arithmetic, Gray code and rotations on #{dut.backend}."
  end
end

if $PROGRAM_NAME == __FILE__
  DecodeTest.sets
  if ENV['BACKENDS']
    ENV.fetch('BACKENDS').split(',').each do |b|
      CIRCT::Test.simulate_raw(DecodeTest::Decode, backend: b.to_sym) { |dut| DecodeTest.run(dut) }
    end
  else
    DecodeTest.run(DecodeTest::Decode.new)
  end
end
