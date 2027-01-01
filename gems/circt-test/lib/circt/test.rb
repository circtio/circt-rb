# frozen_string_literal: true

require 'circt/sim/ruby'
require 'circt/sim' unless RHDL.minimal_runtime?
require_relative 'test/waves'
require_relative 'test/harness'
require_relative 'test/file_check'

module CIRCT
  module Test
    Failure = Typed::Failure
    Timeout = Typed::Timeout

    # Raw simulation leaves initialization and clocking to the caller.
    def self.simulate_raw(component, backend: :ruby, parameters: {}, seed: 1, timeout: nil,
                          log: $stdout, logs: {}, waves: nil, choices: {}, layers: nil, randomize: nil, **options, &block)
      raise ArgumentError, 'Expected a simulation block' unless block
      if component.is_a?(Class) && component <= CIRCT::TypedRawComponent
        stimulus = lambda do |dut|
          capture = Waves.new(waves, dut) if waves
          block.call(dut.configure_test(seed: seed, log: log, logs: logs, timeout: timeout, waves: capture))
        ensure
          capture&.close
        end
        definition = component.elaborate(choices: choices, layers: layers, **parameters)
        seed_state(definition, randomize, seed) if randomize
        return definition.simulate(backend: backend, **options, &stimulus)
      end
      raise ArgumentError, 'Use a typed generator for simulation controls' if waves || timeout || seed != 1 || randomize || !logs.empty?
      return block.call(component.new(**parameters)) if backend == :ruby && options.empty?
      design = CIRCT.compile(component, frontend: :ruby, parameters: parameters)
      CIRCT::Session.open(design, backend: backend, **options, &block)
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
      # Typed sessions also expose set_input/get_output for compatibility.
      # Only the original DSL uses propagate for every vector.
      reference = !dut.is_a?(Typed::PortAccess) && dut.respond_to?(:set_input) && dut.respond_to?(:get_output)
      vectors.each_with_index.map do |vector, index|
        inputs = vector.fetch(:inputs)
        if reference
          inputs.each { |pin, value| dut.set_input(pin, value) }
          dut.propagate
        else
          inputs.each { |pin, value| dut.poke(pin, value) }
          vector[:commit] ? dut.commit : dut.evaluate
        end

        vector.fetch(:outputs).to_h do |pin, expected|
          actual = reference ? dut.get_output(pin) : dut.peek(pin)
          if actual != expected
            name = reference ? :ruby : dut.backend
            raise "#{name} vector #{index} #{inputs.inspect} #{pin} expected=#{expected} actual=#{actual}"
          end
          [pin, actual]
        end
      end
    end
  end
end
