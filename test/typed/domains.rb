# frozen_string_literal: true

ENV['BACKENDS'] ? require('circt') : require('circt/dsl')

module DomainTests
  class Crossing < CIRCT::Component
    input :instream, uint(6)
    input :clk, clock_type
    output :outstream, uint(6)
    behavior do
      bus = clock_domain(:bus)
      gate = bus.synchronous(:gate)
      slower = bus.rational(:div)
      bus.assert_synchronous(gate)
      slower.assert_rational(gate)
      associate(instream, bus)
      associate([clk, outstream], slower)
      line = wire(:line, uint(6))
      associate(line, slower)
      line <= unsafe_domain_cast(instream, slower)
      capture = reg(:capture, uint(6), clock: clk)
      capture <= line
      outstream <= capture
      raise unless domain_of(capture).equal?(slower)
    end
  end

  class Selection < CIRCT::Component
    input :valid, bool
    input :red, uint(4)
    input :blue, uint(4)
    output :result, uint(4)
    behavior do
      local = domain(:region, :Power, volts: 1, managed: true, description: 'on')
      associate([result, valid], local)
      associate(red, domain(:left, :Power, volts: 2, managed: true, description: 'red'))
      associate(blue, domain(:right, :Power, volts: 3, managed: false, description: 'blue'))
      result <= domain_mux(valid, red, blue, local)
    end
  end

  def self.reject(pattern, &block)
    Class.new(CIRCT::Component) { module_name 'Bad'; behavior(&block) }.elaborate
    raise "Expected #{pattern}"
  rescue CIRCT::Typed::Error => e
    raise unless pattern.match?(e.message)
  end

  def self.run
    reject(/synchronous/) { main = clock_domain(:base); main.assert_synchronous(main.rational(:other)) }
    reject(/rational/) { clock_domain(:bus).assert_rational(clock_domain(:other)) }
    reject(/Unknown domain/) { domain_of(input(:a, bool)) }
    reject(/already associated/) do
      a = input(:a, bool)
      associate(a, clock_domain(:bus))
      associate(a, clock_domain(:other))
    end
    reject(/domain crossing/) do
      a, b = input(:a, bool), output(:b, bool)
      associate(a, clock_domain(:bus))
      associate(b, clock_domain(:cpu))
      b <= a
    end
    reject(/domain crossing/) do
      a, b = input(:a, uint(4)), output(:b, uint(4))
      associate(a, clock_domain(:bus))
      associate(b, clock_domain(:cpu))
      b <= a.add_wrap(1)
    end
    exercise = lambda do |dut|
      dut.poke(:instream, 43).step(:clk).expect(:outstream, 43)
      dut.poke(:instream, 27).evaluate.expect(:outstream, 43)
      dut.step(:clk).expect(:outstream, 27)
    end
    return exercise.call(Crossing.new) unless ENV['BACKENDS']

    engines = ENV.fetch('BACKENDS').split(',').map(&:to_sym)
    engines.each do |engine|
      CIRCT::Test.simulate_raw(Crossing, backend: engine, &exercise)
      CIRCT::Test.simulate_raw(Selection, backend: engine) do |dut|
        dut.poke(:valid, 0).poke(:red, 3).poke(:blue, 13).expect(:result, 13)
        dut.poke(:valid, 1).expect(:result, 3)
      end
      puts "Verified clock relationships and custom domain selection on #{engine}."
    end
    return if (engines - %i[ruby graph]).empty?

    fir = Crossing.export(:firrtl)
    raise 'Missing domain declaration' unless fir.include?('domain ClockDomain:') && fir.include?(' domains [')
    raise 'Lost domain information on export' unless Selection.export(:firrtl).include?('domain Power:')
    # Bypass the Ruby check to prove that native compilation actually asks
    # CIRCT to check the domains on replay.
    bad = fir.sub(/unsafe_domain_cast\(instream, [^)]+\)/, 'instream')
    begin
      CIRCT.compile(bad, frontend: :firrtl)
      raise 'Compiler accepted an illegal crossing'
    rescue StandardError => e
      raise unless e.message.include?('illegal domain crossing')
    end
  end
end
DomainTests.run
