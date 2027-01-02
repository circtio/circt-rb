# frozen_string_literal: true

module RHDL
  module DSL
    module Bundle
      extend RHDL::Support::Concern

      class_methods do
        def input_bundle(name, bundle_class, flipped: false)
          fields = bundle_class.fields.to_h do |field|
            direction = flipped ? field.flipped_direction : field.direction
            type = uint(field.width)
            [field.name, direction == :input ? type.flipped : type]
          end
          io(name, bundle(**fields))
        end

        def output_bundle(name, bundle_class, flipped: true)
          input_bundle(name, bundle_class, flipped: flipped)
        end
      end
    end
  end
end
