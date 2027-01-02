# frozen_string_literal: true

require 'circt' if ENV['BACKENDS']
require 'circt/test'
require 'stringio'
require 'tmpdir'

class GuardedChild < CIRCT::Component
  clocked!
  input :request, bool
  input :amount, uint(8)
  output :done, bool
  behavior do
    done <= reg_next(request, init: false)
    assume(amount != 255, 'invalid stimulus', name: :legal)
    when_(request) do
      assert(amount < 100, 'limit exceeded', name: :limit)
      cover(amount == 17, name: :seventeen)
      printf("amount=%0d\n", amount)
    end
    assert_next(request, done, 'no acknowledgement', name: :next_ack)
  end
end

class Checker < CIRCT::Component
  clocked!
  input :msg, bundle(valid: bool, amount: uint(8))
  input :finish, bool
  input :fail_next, bool
  output :done, bool
  behavior do
    child = instance(:child, GuardedChild)
    child.request <= msg.valid
    child.amount <= msg.amount
    done <= child.done
    cover(rose(done), name: :requests)
    assert_eventually(fail_next, done, within: 3, name: :deadline)
    when_(finish) { stop }
  end
end

def failure(kind, *pieces)
  yield
  raise "Missing #{kind}"
rescue kind => e
  pieces.each { |text| raise "#{text.inspect} missing from #{e.message}" unless e.message.include?(text) }
end

def check_verification(backend, waves)
  io = StringIO.new
  replay = Random.new(44)
  CIRCT::Test.simulate(Checker, backend: backend, seed: 44, log: io, waves: waves, additional_reset_cycles: 2) do |dut|
    raise 'reset procedure' unless dut.cycle == 3
    raise 'seed' unless dut.random.rand(1000) == replay.rand(1000)
    dut.poke(:msg, valid: true, amount: 17).step.expect(:done, true)
    dut.poke([:msg, :valid], false)
    dut.step_until(:done, false, max_cycles: 2)
    dut.expect(:done, false)
    raise dut.coverage.inspect unless dut.coverage.fetch('child.seventeen') == 1 && dut.coverage.fetch('requests') == 1
    raise io.string unless io.string == "amount=17\n"
    dut.poke(:finish, true)
    dut.run_until_finished(max_cycles: 3)
    raise 'stop ignored' unless dut.finished?
  end
  vcd = File.read(waves)
  raise 'missing pins' unless vcd.include?('$enddefinitions') && vcd.include?('msg_amount') && vcd.include?('#10')
  CIRCT::Test.simulate(Checker, backend: backend, seed: 44, log: io) do |dut|
    failure(CIRCT::Test::Timeout, 'seed=44', 'done') { dut.step_until(:done, true, max_cycles: 2) }
    failure(CIRCT::Test::Failure, 'actual=0', backend.to_s, 'verification.rb') { dut.expect(:done, 1) }
    dut.poke(:msg, valid: true, amount: 158)
    failure(CIRCT::Test::Failure, 'child.limit', 'limit exceeded', 'verification.rb', 'cycle=4', 'seed=44') { dut.step }
  end
  CIRCT::Test.simulate(Checker, backend: backend, log: io) do |dut|
    dut.poke([:msg, :amount], 255)
    failure(CIRCT::Test::Failure, 'child.legal', 'invalid stimulus') { dut.step }
  end
  CIRCT::Test.simulate(Checker, backend: backend, log: io) do |dut|
    dut.poke(:fail_next, true).step.poke(:fail_next, false)
    failure(CIRCT::Test::Failure, 'deadline') { dut.step(cycles: 3) }
  end
  CIRCT::Test.simulate_raw(Checker, backend: backend, log: io, timeout: 2) do |dut|
    dut.reset
    dut.step
    failure(CIRCT::Test::Timeout, 'cycle=2') { dut.step }
  end
  puts "Checked reset, replay, waves, checks, print, coverage, temporal failures and timeout on #{backend}."
end

Dir.mktmpdir do |dir|
  ENV.fetch('BACKENDS', 'ruby').split(',').each { |name| check_verification(name.to_sym, File.join(dir, 'test.vcd')) }
end
