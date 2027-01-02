# frozen_string_literal: true

module RHDL
  module DSL
    # Keep class declaration and elaboration independent of either backend.
    # Loading before Class#new also covers custom initializers that call super.
    module InstanceFactory
      def new(*args, **kwargs, &block)
        RHDL::DSL.require_ruby!
        return super unless kwargs.key?(:backend) && !parameters.key?(:backend)
        return super if instance_method(:initialize).parameters.any? { |kind, key| key == :backend && %i[key keyreq].include?(kind) }

        # Existing classes may accept a positional name only. Keep the
        # simulation choice out of their hardware parameters and callbacks.
        backend = kwargs.delete(:backend)
        allocate.tap do |dut|
          dut.instance_variable_set(:@simulation_backend, backend)
          dut.send(:initialize, *args, **kwargs, &block)
        end
      end
    end

    def self.require_ruby!
      return if @ruby_loaded
      # Direct board and DSL users reach this loader on first simulation.
      # Respect an explicit require of circt/sim/ruby and tool-free shells.
      implicit = require 'circt/sim/ruby'
      CIRCT::Sim.prefer_graph! if implicit && defined?(Gem) && !RHDL.minimal_runtime?
      @ruby_loaded = true
    rescue LoadError => error
      raise unless error.path == 'circt/sim/ruby'
      raise LoadError, "Ruby simulation requires circt-sim-ruby. Install it and require 'circt/sim/ruby'."
    end

    def self.require_compiler!
      return if @compiler_loaded
      raise LoadError, 'Compilation is unavailable in the minimal Ruby runtime' if RHDL.minimal_runtime?
      require 'circt/core'
      @compiler_loaded = true
    rescue LoadError => error
      raise unless error.path == 'circt/core'
      raise LoadError, "Compilation requires circt-core. Install it and require 'circt/core'."
    end
  end
end
