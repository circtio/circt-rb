# frozen_string_literal: true

require 'circt' if ENV['BACKENDS']
require 'circt/test'
require 'stringio'

class CountHarness < CIRCT::Test::Harness
  parameter :limit, default: 4
  parameter :good, default: true
  test do
    simulation_test :DefaultRun, max_cycles: 5, seed: 33
    simulation_test :Brief, max_cycles: 1
    count = reg(:count, uint(8), init: 0)
    count <= count.add_wrap(1)
    done <= (count == limit)
    success <= done & good
    cover(count == 1, name: :started)
  end
end

class PayloadHarness < CIRCT::Component
  clocked!
  FLAVOR = enum(vanilla: 1, cherry: 4, coffee: 5)
  input :items, vec(3, bundle(token: uint(67), n: sint(5), flavor: FLAVOR))
  input :toggle, bool
  output :echo, -> { self[:items].type }
  output :respond, bool
  behavior do
    echo <= self[:items]
    respond <= reg_next(toggle, init: false)
  end
end

def must_fail(klass, pattern)
  yield
  raise "Expected #{pattern}"
rescue klass => e
  raise unless pattern.match?(e.message)
end

def random_trace(backend, seed)
  log = StringIO.new
  samples = []
  CIRCT::Test.simulate(PayloadHarness, backend: backend, waves: log, seed: seed) do |dut|
    dut.disable_waves
    packet = {token: 1 << 66, n: -3, flavor: :cherry}
    words = Array.new(3, packet)
    dut.poke(:items, words).expect(:echo, words)
    must_fail(CIRCT::Test::Failure, /echo/) { dut.expect(:echo, [packet]) }
    must_fail(CIRCT::Test::Failure, /echo/) { dut.expect([:echo, 1], token: 1 << 66) }
    6.times do
      dut.randomize_inputs
      data = dut.peek(:items)
      samples << data
      raise if dut.peek_boolean(:reset)
      raise unless data.all? { |d| d[:n].between?(-16, 15) && [1, 4, 5].include?(d[:flavor]) }
      dut.expect_partial(:echo, 1 => {token: data[1][:token]}, 2 => {flavor: data[2][:flavor]})
      dut.step.expect(:respond, dut.peek(:toggle))
    end
    dut.enable_waves
    dut.poke(:toggle, true).run_until_success(:respond, max_cycles: 2)
    must_fail(CIRCT::Typed::Error, /one-bit/) { dut.peek_boolean([:items, 1, :token]) }
    must_fail(CIRCT::Test::Failure, /items.*token/) do
      dut.expect_partial(:items, 1 => {token: samples.last[1][:token] ^ 1})
    end
    must_fail(CIRCT::Typed::Error, /output/) { dut.randomize_inputs(:echo) }
  end
  raise 'Missing VCD pause/resume' unless log.string.include?('$dumpoff') && log.string.include?('$dumpon')
  samples
end

baseline = random_trace(:ruby, 3001)
raise 'Different seeds produced identical data' if random_trace(:ruby, 3002) == baseline
ENV.fetch('BACKENDS', 'ruby').split(',').map(&:to_sym).each do |backend|
  raise 'Stimulus is not reproducible' unless random_trace(backend, 3001) == baseline
  results = CIRCT::Test.simulate_tests({
    short: [CountHarness, {limit: 2}], normal: CountHarness
  }, backend: backend, seed: 21, max_cycles: 4)
  raise results.inspect unless results.keys == %i[short normal] && results.values.map(&:cycles) == [2, 4]
  raise unless results[:normal].coverage == {'started' => 1} && results[:short].seed == 21
  must_fail(CIRCT::Test::Failure, /count_harness.*seed=33.*success/) do
    CIRCT::Test.simulate_test(CountHarness, backend: backend, seed: 33, parameters: {good: false}, max_cycles: 5)
  end
  must_fail(CIRCT::Test::Timeout, /count_harness.*done/) do
    CIRCT::Test.simulate_test(CountHarness, backend: backend, max_cycles: 1)
  end
  marked = CIRCT::Test.run_test(CountHarness, :DefaultRun, backend: backend, parameters: {limit: 3})
  raise unless marked.cycles == 3 && marked.seed == 33
  must_fail(CIRCT::Test::Timeout, /Brief/) { CIRCT::Test.run_test(CountHarness, :Brief, backend: backend) }
  must_fail(ArgumentError, /Missing/) { CIRCT::Test.run_test(CountHarness, :Missing, backend: backend) }
  puts "Checked test harness results, failure, timeout, tracing and repeatable typed stimulus on #{backend}."
end
