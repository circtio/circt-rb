# frozen_string_literal: true

module RHDL
  module DSL
    # Keep class declaration and elaboration independent of either backend.
    # Loading before Class#new also covers custom initializers that call super.
    module InstanceFactory
      def new(*args, **kwargs, &block)
        RHDL::DSL.require_ruby!
        super
      end
    end

    def self.require_ruby!
      return if @ruby_loaded
      require 'circt/sim/ruby'
      @ruby_loaded = true
    rescue LoadError => error
      raise unless error.path == 'circt/sim/ruby'
      raise LoadError, "Ruby simulation requires circt-sim-ruby. Install it and require 'circt/sim/ruby'."
    end

    def self.require_compiler!
      return if @compiler_loaded
      raise LoadError, 'Compilation is unavailable in the minimal Ruby runtime' if RHDL.minimal_runtime?
      require 'circt/core'
      require 'rhdl/synth'
      @compiler_loaded = true
    rescue LoadError => error
      raise unless error.path == 'circt/core'
      raise LoadError, "Compilation requires circt-core. Install it and require 'circt/core'."
    end
  end
end
