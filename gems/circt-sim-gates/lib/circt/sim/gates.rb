# frozen_string_literal: true

require 'circt/sim'
require 'circt/synth'
require 'rhdl/sim/native/netlist/simulator'

module RHDL
  module Sim
    class << self
      # Canonical gate-level simulation entrypoint.
      # Lower a verified CIRCT design or an array of wired component instances.
      # Design ports use the bound top symbol as their instance prefix.
      def gate_level(components, backend: :interpreter, lanes: 64, name: 'design')
        backend = normalize_gate_backend(backend)
        ir = RHDL::Codegen::Netlist::Lower.from_components(components, name: name)
        RHDL::Sim::Native::Netlist::Simulator.new(
          ir,
          backend: backend,
          lanes: lanes
        )
      end

      private

      def normalize_gate_backend(backend)
        case backend.to_sym
        when :interpreter, :interpret then :interpreter
        when :jit then :jit
        when :compiler, :compile then :compiler
        else
          raise ArgumentError, "Unknown backend: #{backend}. Valid: :interpreter, :jit, :compiler"
        end
      end
    end
  end
end
