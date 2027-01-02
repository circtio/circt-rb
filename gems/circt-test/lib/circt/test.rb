# frozen_string_literal: true

require 'circt/sim/ruby'
require 'circt/sim' unless RHDL.minimal_runtime?
require_relative 'test/waves'
require_relative 'test/harness'
require_relative 'test/file_check'

module CIRCT
  module Test
    Sim.prefer_graph! unless RHDL.minimal_runtime?

    Failure = Typed::Failure
    Timeout = Typed::Timeout

    # Raw simulation leaves initialization and clocking to the caller.
    def self.simulate_raw(component, backend: nil, parameters: {}, seed: 1, timeout: nil,
                          log: $stdout, logs: {}, waves: nil, choices: {}, layers: nil, randomize: nil, **options, &block)
      raise ArgumentError, 'Expected a simulation block' unless block
      raise ArgumentError, 'Expected a component class' unless component.is_a?(Class) && component <= CIRCT::Component
      definition = component.elaborate(choices: choices, layers: layers, **parameters)
      seed_state(definition, randomize, seed) if randomize
      definition.simulate(backend: backend, **options) do |dut|
        capture = Waves.new(waves, dut) if waves
        block.call(dut.configure_test(seed: seed, log: log, logs: logs, timeout: timeout, waves: capture))
      ensure
        capture&.close
      end
    end

    def self.simulate(component, additional_reset_cycles: 0, **options)
      raise ArgumentError, 'Use simulate_raw for an explicit clock and reset' unless component.respond_to?(:clocked?) && component.clocked?
      raise ArgumentError, 'Expected a simulation block' unless block_given?
      raise ArgumentError, 'Invalid reset duration' unless additional_reset_cycles.is_a?(Integer) && additional_reset_cycles >= 0
      simulate_raw(component, **options) do |dut|
        dut.poke(:reset, 0).evaluate
        dut.reset(cycles: 1 + additional_reset_cycles)
        yield dut
      end
    end

    # Run identical pin transitions against a Ruby component or a model
    # session. A commit samples pending edges. Other vectors only settle.
    def self.check(dut, vectors)
      vectors.each_with_index.map do |vector, index|
        inputs = vector.fetch(:inputs)
        inputs.each { |pin, value| dut.poke(pin, value) }
        vector[:commit] ? dut.commit : dut.evaluate

        vector.fetch(:outputs).to_h do |pin, expected|
          actual = dut.peek(pin)
          if actual != expected
            raise "#{dut.backend} vector #{index} #{inputs.inspect} #{pin} expected=#{expected} actual=#{actual}"
          end
          [pin, actual]
        end
      end
    end
  end
end
