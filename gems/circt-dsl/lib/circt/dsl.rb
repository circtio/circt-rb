# frozen_string_literal: true

require 'circt/namespace'
require 'rhdl/support/concern'
require 'rhdl/support/inflections'
require 'rhdl/examples'
require 'rhdl/dsl/loaders'
require_relative 'typed/type'
require_relative 'typed/port_access'
require 'rhdl/dsl/ports'
require 'rhdl/dsl/structure'
require 'rhdl/dsl/vec'
require 'rhdl/dsl/bundle'
require 'rhdl/dsl/bundle_type'
require 'rhdl/dsl/behavior'
require 'rhdl/dsl/bit_range'
require 'rhdl/dsl/sequential'
require 'rhdl/dsl/memory'
require 'rhdl/dsl/state_machine'
require 'rhdl/dsl/component'

module CIRCT
  # Preserve CIRCT.compile for programs requiring only circt/dsl. The
  # singleton method defined by circt/core takes precedence once loaded.
  unless RHDL.minimal_runtime? || respond_to?(:compile)
    module LazyCompiler
      def compile(input, frontend:, **options)
        RHDL::DSL.require_compiler!
        CIRCT::Compiler.new.compile(input, frontend: frontend, **options)
      end
    end
    extend LazyCompiler
    private_constant :LazyCompiler
  end
end

require_relative 'typed/value'
require_relative 'typed/definition'
require_relative 'typed/construction'
require_relative 'typed/hierarchy'
require_relative 'typed/connections'
require_relative 'typed/choices'
require_relative 'typed/writes'
require_relative 'typed/state'
require_relative 'typed/state_machine'
require_relative 'typed/interfaces'
require_relative 'typed/inference'
require_relative 'typed/packed_wiring'
require_relative 'typed/validation'
require_relative 'typed/memory'
require_relative 'typed/storage'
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
