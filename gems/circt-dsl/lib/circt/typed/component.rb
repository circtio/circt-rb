# frozen_string_literal: true

module CIRCT
  module Typed
    class Definition
      def compile(monitors: nil, clocks: nil)
        raise Unsupported, 'Compilation is unavailable in the minimal Ruby runtime' if RHDL.minimal_runtime?
        RHDL::DSL.require_compiler!
        CIRCT::Design.from_definition(self, monitors: monitors, clocks: clocks)
      end
    end
  end

  # Only declared ports are present by default. A generator may opt into
  # implicit clock/reset ports, inherited by its subclasses.
  class Component
    class << self
      def clocked! = (@clocked = true)
      def clocked? = @clocked || (superclass.respond_to?(:clocked?) && superclass.clocked?)
      def clock = clock_type
      def reset = reset_type

      def reset_kind
        @reset_kind || (superclass.reset_kind if superclass.respond_to?(:reset_kind))
      end

      def require_reset(kind)
        @reset_kind = {sync: bool, async: async_reset}.fetch(kind)
      end

      def public_module(value = true)
        @public_module = !!value
      end

      def public_module?
        return @public_module if defined?(@public_module)
        # A child with an inferred Reset needs parent context and cannot
        # be exported as a separately public FIRRTL module.
        return false if external? || (clocked? && !reset_kind)
        !superclass.respond_to?(:public_module?) || superclass.public_module?
      end

      def module_name(value = nil)
        @module_name = value.to_s if value
        @module_name || verilog_module_name
      end

      def verilog_module_name
        # An importer can load a design inside an anonymous module. Ruby
        # prefixes its constants with #<Module:0x...>, which is process-local.
        qualified = name.to_s.sub(/\A#<[^>]+>::/, '')
        parts = qualified.split('::').reject { |p| %w[RHDL HDL Examples].include?(p) }
        parts.empty? ? 'Anonymous' : parts.map(&:underscore).join('_')
      end

      def simulation_callback
        %i[propagate setup_ports].each do |key|
          next unless method_defined?(key)
          callback = instance_method(key)
          return callback if callback.owner.is_a?(Class) && ![Component, SequentialComponent].include?(callback.owner)
        end
        nil
      end

      def simulation_only?
        !behavior_defined? && !sequential_defined? && !state_machine_defined? && !structure_defined? &&
          _memories.empty? && _lookup_tables.empty? && !simulation_callback.nil?
      end

      def elaborate(top_name: nil, choices: {}, layers: nil, memory_data: {}, bindings: {}, **parameters)
        Typed::Definition.new(self, parameters, top_name: top_name, choices: choices,
                              layers: layers, memory_data: memory_data, bindings: bindings)
      end

      def to_circt_design(top_name: nil, parameters: {}, fresh: false, choices: {}, layers: nil, memory_data: {})
        RHDL::DSL.require_compiler!
        Design.compile(self, top_name: top_name, parameters: parameters, fresh: fresh,
                       choices: choices, layers: layers, memory_data: memory_data)
      end

      def export(target, top_name: nil, parameters: {}, choices: {}, layers: nil)
        elaborate(top_name: top_name, choices: choices, layers: layers, **parameters).export(target).fetch('text')
      end

      def prove(bound:, top_name: nil, parameters: {}, choices: {}, layers: nil)
        dut = elaborate(top_name: top_name, choices: choices, layers: layers, **parameters)
        Typed::Proof.new(dut.export(:bmc, bound: bound))
      end

      def to_mlir_hierarchy(**options) = to_circt_design(**options).mlir

      def to_verilog(extra_args: [], **options)
        return export(:system_verilog, **options) if extra_args.empty?
        RHDL::DSL.require_compiler!
        RHDL::Codegen.verilog_from_mlir(export(:verilog_mlir, **options), extra_args: extra_args)
      end
      alias to_verilog_hierarchy to_verilog
    end

    def self.from_definition(definition, backend: nil)
      RHDL::DSL.require_ruby!
      raise Typed::Error, 'Expected a definition of this generator' unless definition.klass == self
      allocate.tap { |dut| dut.send(:initialize_simulation, definition, backend) }
    end

    def parameter_values = @definition.params

    def to_circt_design(top_name: nil, fresh: false)
      RHDL::DSL.require_compiler!
      Design.compile_instance(self, top_name: top_name, fresh: fresh)
    end
  end
end
