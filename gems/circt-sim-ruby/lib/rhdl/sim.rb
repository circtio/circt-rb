# frozen_string_literal: true

require 'circt/dsl'
require 'circt/typed/simulation'
require_relative 'sim/signal_value'
require_relative 'sim/wire'
require_relative 'sim/clock'
require_relative 'sim/dependency_graph'
require_relative 'sim/component'
require_relative 'sim/simulator'

module CIRCT
  module Sim
    # circt/test can be installed separately. Delay activating its optional
    # graph backend until a user asks for the default hardware simulator.
    def self.prefer_graph!
      @prefer_graph = true
    end

    def self.graph_available?
      return true if defined?(GraphInterpreter)
      return false unless @prefer_graph
      require 'circt/graph_interpreter'
      true
    rescue LoadError => e
      raise unless e.path == 'circt/graph_interpreter'
      @prefer_graph = false
    end
    private_class_method :graph_available?

    # A software callback needs a Ruby host. Select it before opening any
    # native handles. Errors from portable hardware must reach the caller.
    def self.interactive_frame(definition, backend)
      backend ||= !software?(definition) && graph_available? ? :graph : :ruby
      definition.require_simulation!(backend)
      case backend
      when :ruby then Typed::Frame.new(definition)
      when :graph
        require 'circt/graph_interpreter'
        GraphInterpreter::Frame.new(definition)
      else raise Typed::Unsupported, "Unknown interactive backend #{backend.inspect}"
      end
    end

    def self.software?(definition)
      definition.klass.simulation_only? || !definition.callbacks.empty? ||
        definition.children.each_value.any? { |child| software?(child) }
    end
    private_class_method :software?
  end
end
