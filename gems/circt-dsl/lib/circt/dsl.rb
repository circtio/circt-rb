# frozen_string_literal: true

require 'circt/namespace'
require 'rhdl/dsl'
require 'rhdl/support/inflections'
require 'circt/core' unless RHDL.minimal_runtime?
require 'rhdl/dsl/codegen'
require 'rhdl/sim'
require 'rhdl/examples'

module RHDL
  class Component
    include DSL
    include DSL::Behavior
  end
end

module CIRCT
  DSL = RHDL::DSL
  Component = Sim::Component
  SequentialComponent = Sim::SequentialComponent
end

require_relative 'typed/type'
require_relative 'typed/value'
require_relative 'typed/definition'
require_relative 'typed/connections'
require_relative 'typed/inference'
require_relative 'typed/memory'
require_relative 'typed/simulation'
require_relative 'typed/component'
require_relative 'typed/session'
