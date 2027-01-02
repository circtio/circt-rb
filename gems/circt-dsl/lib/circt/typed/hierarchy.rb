# frozen_string_literal: true

module CIRCT
  module Typed
    class Definition
      # Share only within this elaboration. A fresh top-level call must see
      # changes in Ruby closures and mutable defaults. The simulator creates
      # a separate frame for every occurrence of a definition.
      def child_definition(generator, params)
        signature = [generator, params, @module_prefix]
        child = @specializations[signature] ||= Definition.new(
          generator, params, ancestors: @ancestors, choices: @selections,
          layers: @enabled_layers, prefix: @module_prefix, specializations: @specializations
        )
        @option_groups.merge!(child.option_groups)
        @declared_layers.concat(child.declared_layers)
        child
      end

      def instance(name, generator, **params)
        raise Error, 'Expected a component class' unless generator.is_a?(Class) && generator <= Component
        bound = @bound_instances.delete(name.to_sym)
        child = bound || child_definition(generator, params)
        raise Error, "Expected an elaborated definition for #{name}" unless child.is_a?(Definition)

        # A child's inputs are sinks when viewed through its instance.
        fields = child.ports.transform_values { |v| v.direction == :source ? v.type.flipped : v.type }
        item = {name: name.to_sym, op: :instance, module: child.name}
        if bound && !params.empty?
          item[:parameters] = params.to_h do |key, value|
            raise Error, "Expected integer binding for #{name}.#{key}" unless value.is_a?(Integer)
            [key.to_s, value.to_s]
          end
        end
        inst = add(bundle(**fields), **item)
        @children[inst.id] = child
        if !bound && generator.clocked?
          connect(inst[:clock], clock)
          connect(inst[:reset], reset)
        end
        inst
      end

      def declare_instances
        @klass._instance_defs.each do |decl|
          at_source(decl[:loc]) do
            instance(decl[:name], decl[:component_class], **@klass.resolve_child_parameters(decl, @params))
          end
        end
        @klass._connection_defs.each do |mapping|
          at_source(mapping[:loc]) do
            from = endpoint(mapping[:source])
            dest = mapping[:dest]
            targets = dest.is_a?(Array) && dest.first.is_a?(Array) ? dest : [dest]
            targets.each { |target| wire_port(endpoint(target), from) }
          end
        end
        @children.each { |id, child| complete_instance(@values[id], child) }
      end

      def at_source(loc)
        previous, @current_origin = @current_origin, loc
        yield
      rescue Error => e
        raise if !loc || e.message.include?(loc.join(':'))
        raise e.class, "#{e.message} at #{loc.join(':')}", e.backtrace
      ensure
        @current_origin = previous
      end

      private

      def endpoint(ref)
        return ref if ref.is_a?(Integer) || ref.equal?(true) || ref.equal?(false)
        return self[ref] unless ref.is_a?(Array)
        instance, pin, *rest = ref
        value = self[instance]
        child = @children.fetch(value.id) { raise Error, "Expected instance #{instance}" }
        path = child.pin_aliases.fetch(pin.to_sym) { [pin] }
        (path + rest).reduce(value, :[])
      end

      def wire_port(dst, src)
        # Classic clocks may be raw one-bit pins on the outer wrapper.
        # An imported MLIR module has an actual !seq.clock pin.
        if dst.type.kind == :clock
          src = lit(src, width: 1) unless src.is_a?(Value)
          src = src.as_clock unless src.type.kind == :clock
        elsif src.is_a?(Value) && src.type.kind == :clock && dst.type.integer? && dst.type.width == 1
          src = src.as_uint
        end
        connect(dst, src)
      end

      # Class-level port maps tie unused inputs to their declared default
      # (zero otherwise). Explicit instances created inside generation blocks
      # remain subject to full connection validation.
      def complete_instance(inst, child)
        driven = @drivers.fetch(inst.id, []).to_h { |path, _| [path, true] }
        child.ports.each do |key, port|
          port.type.each_leaf do |path, field, _|
            next unless Typed.input_leaf?(port, path)
            next if driven.key?([key, *path])
            at_source(@items[inst.id][:loc]) do
              raw = child.port_defaults.fetch(key, 0)
              raw = path.reduce(raw) { |value, member| value.respond_to?(:fetch) ? value.fetch(member) : value }
              value = case field.kind
                      when :async_reset then lit(raw, width: 1).as_async_reset
                      when :reset then lit(raw, width: 1).as_bool
                      else raw
                      end
              wire_port(path.reduce(inst[key], :[]), value)
            end
          end
        end
      end
    end
  end
end
