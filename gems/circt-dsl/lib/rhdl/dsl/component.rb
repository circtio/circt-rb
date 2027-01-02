# frozen_string_literal: true

module CIRCT
  DSL = RHDL::DSL

  class Component
    extend DSL::InstanceFactory, Typed::Types
    include DSL::Ports, DSL::Structure, DSL::Behavior, DSL::Sequential,
            DSL::Memory, DSL::StateMachine, DSL::Vec, DSL::Bundle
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
