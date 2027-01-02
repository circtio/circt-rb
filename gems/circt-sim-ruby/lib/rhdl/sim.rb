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
    # Keep a reference-only shell and software callbacks independent of
    # the graph gem. Load it when a hardware session first needs it.
    def self.prefer_graph!
      @prefer_graph = true
    end

    def self.require_graph!
      require 'circt/graph_interpreter'
    rescue LoadError => e
      raise unless e.path == 'circt/graph_interpreter'
      raise LoadError, 'Hardware simulation requires circt-graph-interpreter. ' \
                       'Use backend: :ruby to select the reference interpreter explicitly.'
    end
    private_class_method :require_graph!

    # A software callback needs a Ruby host. Select it before opening any
    # native handles. Errors from portable hardware must reach the caller.
    def self.interactive_frame(definition, backend)
      backend ||= if (@prefer_graph || defined?(GraphInterpreter)) && !software?(definition)
                    :graph
                  else
                    :ruby
                  end
      definition.require_simulation!(backend)
      case backend
      when :ruby then Typed::Frame.new(definition)
      when :graph
        require_graph!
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
