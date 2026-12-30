# frozen_string_literal: true

require_relative '../host'

module RHDL
  module Codegen
    module CIRCT
      module FIRRTL
        # Carry information absent from FIRRTL 5.1 on the operations it
        # describes. Restore it through the typed host on the HW copy only.
        module Attributes
          def self.apply(mlir)
            return mlir unless mlir.include?('circt_rb_')

            Host.firrtl_attributes(mlir)
          end

          private

          def preserve_storage(id)
            target = "~#{@top_name}|#{@module_name}>#{id}"
            @annotations << { 'class' => 'firrtl.transforms.DontTouchAnnotation', 'target' => target }
            target
          end

          def annotate_attribute(id, description)
            target = id ? preserve_storage(id) : "~#{@top_name}|#{@module_name}"
            @annotations << { 'class' => 'firrtl.AttributeAnnotation', 'target' => target, 'description' => description }
          end

          def annotate_preset(id, bits, value)
            annotate_attribute(id, "circt_rb_preset_v1_#{packed_attribute(bits, value)}")
          end

          # Each module represents a complete elaboration. Preserve the
          # concrete binding for inspection and downstream RTL consumers.
          def annotate_parameters
            @mod.parameters&.each do |key, value|
              case value
              when Integer
                bits = [value.abs.bit_length + (value.negative? ? 1 : 0), 1].max
              when true, false
                bits = 1
                value = value ? 1 : 0
              else
                next
              end
              signed = value.negative? ? 's' : ''
              annotate_attribute(nil, "circt_rb_param_v1_#{signed}#{packed_attribute(bits, value)}_#{FIRRTL.sanitize(key)}")
            end
          end

          def packed_attribute(bits, value)
            "#{bits}_#{(value & ((1 << bits) - 1)).to_s(16)}"
          end
        end
      end
    end
  end
end
