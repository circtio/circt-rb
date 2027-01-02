# frozen_string_literal: true

require 'rhdl/codegen/circt/host'
require_relative 'report'
require_relative 'firrtl/component'

module RHDL
  module Codegen
    module CIRCT
      module Source
        module FIRRTL
          module_function

          def read(text, top: nil, path: nil, parameters: {}, **options)
            raise ArgumentError, "Unsupported FIRRTL options: #{options.keys.join(', ')}" unless options.empty?

            unit = NativeCore.request('import.firrtl', text: text, top: top, path: path, parameters: parameters)
            top = unit.fetch('top')
            modules = unit.fetch('modules')
            metadata = unit.fetch('metadata')
            names = modules.keys.to_h { |name| [name, class_name(name)] }
            raise ArgumentError, 'FIRRTL modules collide as Ruby class names' if names.values.uniq.size != names.size

            sources = modules.to_h do |name, plan|
              source = metadata.fetch('modules').fetch(name).fetch('source')
              [name, Component.new(name, plan, names, source).generate]
            end
            Report.new(top: top, sources: sources, metadata: metadata)
          rescue ArgumentError, RuntimeError, KeyError, IndexError => e
            Report.failure(top, :firrtl, e)
          end

          # ComponentTree and Raise both resolve module constants this way.
          def class_name(name)
            tokens = name.gsub(/([A-Z]+)([A-Z][a-z])/, '\1_\2')
                         .gsub(/([a-z\d])([A-Z])/, '\1_\2').split(/[^a-zA-Z0-9]+/)
            value = tokens.map(&:capitalize).join
            raise ArgumentError, "Unsupported FIRRTL module name #{name.inspect}" if value.empty?

            value.match?(/\A\d/) ? "M#{value}" : value
          end
        end
      end
    end
  end
end
