# frozen_string_literal: true

require 'circt/sim'

module CIRCT
  module Test
    # Raw simulation leaves initialization and clocking to the caller.
    def self.simulate_raw(component, backend: :ruby, parameters: {}, **options, &block)
      raise ArgumentError, 'Expected a simulation block' unless block
      return block.call(component.new(**parameters)) if backend == :ruby && options.empty?
      if component.respond_to?(:elaborate) && defined?(CIRCT::TypedRawComponent) && component <= CIRCT::TypedRawComponent
        return component.elaborate(**parameters).simulate(backend: backend, **options, &block)
      end
      design = CIRCT.compile(component, frontend: :ruby, parameters: parameters)
      CIRCT::Session.open(design, backend: backend, **options, &block)
    end

    def self.simulate(component, additional_reset_cycles: 0, **options)
      raise ArgumentError, 'Use simulate_raw for an explicit clock and reset' unless component.respond_to?(:clocked?) && component.clocked?
      simulate_raw(component, **options) do |dut|
        dut.reset(cycles: 1 + additional_reset_cycles)
        yield dut
      end
    end

    # Run identical pin transitions against a Ruby component or a model
    # session. A commit samples pending edges. Other vectors only settle.
    def self.check(dut, vectors)
      reference = dut.respond_to?(:set_input) && dut.respond_to?(:get_output)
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
