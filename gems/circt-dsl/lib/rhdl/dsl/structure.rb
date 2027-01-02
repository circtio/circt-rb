# frozen_string_literal: true

module RHDL
  module DSL
    # Structural declarations are bound after dimensions are known. Preserve
    # the per-instance map for tools that inspect wiring at the Ruby source.
    module Structure
      extend RHDL::Support::Concern

      class_methods do
        def _instance_defs
          @_instance_defs ||= inherited_list(:_instance_defs, []).map do |decl|
            decl.merge(connections: decl[:connections].dup)
          end
        end

        def _connection_defs = (@_connection_defs ||= inherited_list(:_connection_defs, []))
        def structure_defined? = !_instance_defs.empty?

        def instance(name, component_class, **params)
          loc = caller_locations(1, 1).first
          decl = {
            name: name.to_sym, component_class: component_class, module_name: component_class.module_name,
            parameters: params, connections: {}, loc: [loc.path, loc.lineno]
          }
          _instance_defs << decl
          @_index[decl[:name]] = decl if @_index
        end

        def port(mappings)
          loc = caller_locations(1, 4).find { |frame| !frame.path.start_with?(File.dirname(__FILE__)) }
          @_index ||= _instance_defs.to_h { |instance| [instance[:name], instance] }
          mappings.each do |source, dest|
            _connection_defs << {source: source, dest: dest, loc: [loc.path, loc.lineno]}
            targets = dest.is_a?(Array) && dest.first.is_a?(Array) ? dest : [dest]
            targets.each { |pin| record_pin(pin, source) }
            record_pin(source, dest)
          end
        end

        private

        def record_pin(pin, source)
          return unless pin.is_a?(Array)
          instance, key = pin
          decl = @_index[instance.to_sym]
          decl[:connections][key.to_sym] = source if decl
        end
      end
    end
  end
end
