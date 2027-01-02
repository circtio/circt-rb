# frozen_string_literal: true

module RHDL
  module DSL
    def self.included(base)
      base.extend(InstanceFactory, CIRCT::Typed::Types)
      base.include(Ports, Structure, Behavior, Sequential, Memory, StateMachine, Vec, Bundle)
    end
  end
end

module CIRCT
  DSL = RHDL::DSL

  class Component
    include DSL
    include Typed::PortAccess
  end

  class SequentialComponent < Component
  end
end

module RHDL
  Component = CIRCT::Component

  module Sim
    Component = CIRCT::Component
    SequentialComponent = CIRCT::SequentialComponent
  end
end
