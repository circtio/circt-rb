# frozen_string_literal: true

require 'circt/namespace'
require 'rhdl/dsl'
require 'rhdl/support/inflections'
require 'rhdl/dsl/codegen' unless RUBY_ENGINE == 'mruby'
require 'rhdl/dsl/component'
require 'rhdl/dsl/bundle_type'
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

# The browser's mruby build omits Regexp, which typed elaboration needs.
# Minimal CRuby still runs typed generators without loading the compiler.
unless RUBY_ENGINE == 'mruby'
  require_relative 'typed/type'
  require_relative 'typed/value'
  require_relative 'typed/definition'
  require_relative 'typed/connections'
  require_relative 'typed/interfaces'
  require_relative 'typed/inference'
  require_relative 'typed/validation'
  require_relative 'typed/memory'
  require_relative 'typed/port_access'
  require_relative 'typed/component'
  require_relative 'typed/session'
  require_relative 'typed/utilities'
  require_relative 'typed/decode'
  require_relative 'typed/checks'
  require_relative 'typed/printing'
  require_relative 'typed/stimulus'
  require_relative 'typed/services'
  require_relative 'typed/property'
  require_relative 'typed/intrinsics'
  require_relative 'typed/mirror'
  require_relative 'typed/domains'
end
