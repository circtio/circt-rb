# frozen_string_literal: true

require 'circt/dsl'

# Load simulation components in dependency order

# Base types (no dependencies)
require_relative 'sim/signal_value'

# Performance optimizations (no dependencies)
require_relative 'sim/mask_cache'

# Wire hierarchy (Wire depends on SignalValue, Clock extends Wire)
require_relative 'sim/wire'
require_relative 'sim/clock'

# Simulation proxy hierarchy (OutputProxy extends SignalProxy)
# Note: ValueProxy, SignalProxy, and OutputProxy have cross-references
# in their resolve() methods, but these are runtime references not load-time
require_relative 'sim/value_proxy'
require_relative 'sim/signal_proxy'
require_relative 'sim/output_proxy'

# Proxy pooling (depends on ValueProxy being defined)
require_relative 'sim/proxy_pool'

# Behavior contexts (depend on proxy classes and pool)
require_relative 'sim/context'

# Dependency tracking for event-driven simulation
require_relative 'sim/dependency_graph'

# Aggregate types (Bundle and Vec)
require_relative 'sim/bundle'
require_relative 'sim/vec'

# Main simulation classes
require_relative 'sim/component'
require_relative 'sim/simulator'
require_relative 'sim/sequential_component'

module RHDL
  module Sim
    class << self
      # Wires, components and block definitions use object identity by
      # default. mruby only provides the ordinary Hash implementation.
      def identity_hash
        map = {}
        map.compare_by_identity if map.respond_to?(:compare_by_identity)
        map
      end
    end
  end
end

require_relative 'sim/dsl'
require 'circt/typed/simulation' unless RUBY_ENGINE == 'mruby'
