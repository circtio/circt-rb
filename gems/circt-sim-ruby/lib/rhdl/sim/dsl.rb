# frozen_string_literal: true

module RHDL
  module DSL
    # Instance methods for runtime simulation
    def initialize(**generics)
      @port_values = {}
      @signal_values = {}

      # Set generics
      generics.each do |name, value|
        instance_variable_set("@#{name}", value)
      end

      # Initialize ports and signals to 0
      self.class._ports.each { |p| @port_values[p.name] = 0 }
      self.class._signals.each { |s| @signal_values[s.name] = s.default || 0 }
    end

    def set_input(name, value)
      @port_values[name] = value
    end

    def get_output(name)
      @port_values[name]
    end

    def get_signal(name)
      @signal_values[name]
    end
  end
end

require_relative 'dsl/connections'
require_relative 'dsl/behavior'
require_relative 'dsl/sequential'
require_relative 'dsl/memory'
require_relative 'dsl/state_machine'
