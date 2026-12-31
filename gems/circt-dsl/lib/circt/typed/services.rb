# frozen_string_literal: true

module CIRCT
  # A typed black-box interface. The implementation may come from the
  # downstream project or be supplied inline as a SystemVerilog file.
  class TypedExternal < TypedRawComponent
    class << self
      def external(defname, parameters: {})
        @defname, @external_parameters = defname, parameters
      end

      def inline_rtl(text)
        @inline_rtl = String(text).dup.freeze
      end

      def rtl_file(path)
        inline_rtl(File.read(path))
      end

      def external_definition(context)
        params = (@external_parameters || {}).transform_values do |value|
          value.is_a?(Proc) ? context.instance_exec(&value) : value
        end
        {defname: @defname || module_name, inline: @inline_rtl, parameters: params}.compact
      end
    end
  end

  module Typed
    class Proof
      attr_reader :bound, :checks
      def initialize(result)
        @passed = result.fetch('passed')
        @bound = result.fetch('bound')
        @checks = result.fetch('checks').freeze
        freeze
      end
      def passed? = @passed
    end

    class Definition
      attr_reader :variants, :layers, :option_groups, :declared_layers

      def setup_services(choices, layers)
        @selections = choices.transform_keys(&:to_sym).transform_values(&:to_sym)
        @enabled_layers = layers&.map(&:to_s)
        @variants, @layers, @option_groups, @declared_layers = {}, {}, {}, []
        @objects, @annotations, @special = [], [], []
        @special << :external if @klass <= TypedExternal
      end

      def export(target, bound: nil)
        unless defined?(CIRCT::NativeCore)
          raise Unsupported, 'Compilation is unavailable in the minimal Ruby runtime'
        end
        CIRCT::NativeCore.request('typed.export', {circuit: native_graph, target: target, bound: bound}.compact)
      end

      def module_options
        external = @klass.external_definition(self) if @klass <= TypedExternal
        options = {objects: @objects, annotations: @annotations, external: external}
        options[:domains] = domain_graph if @domains
        options
      end

      def require_simulation!(backend)
        if !@special.empty?
          raise Unsupported, "#{backend} cannot simulate #{name} (#{@special.uniq.join(', ')}). " \
                             'Use export(:system_verilog), export(:hw_mlir) or prove for this design.'
        end
        @children.each_value { |child| child.require_simulation!(backend) }
      end

      def child_definition(generator, params)
        child = Definition.new(generator, params, ancestors: @ancestors, choices: @selections, layers: @enabled_layers)
        @option_groups.merge!(child.option_groups)
        @declared_layers.concat(child.declared_layers)
        child
      end

      def validate_selections
        unknown = @selections.keys - @option_groups.keys
        raise Error, "Unknown instance options #{unknown}" unless unknown.empty?
        missing = Array(@enabled_layers) - @declared_layers
        raise Error, "Unknown layers #{missing}" unless missing.empty?
      end

      def instance_choice(name, default:, option:, choices:, **params)
        option = option.to_sym
        choices = choices.transform_keys(&:to_sym)
        raise Error, 'An instance choice needs alternatives' if choices.empty?
        if @option_groups[option] && @option_groups[option] != choices.keys.sort
          raise Error, "Inconsistent option group #{option}"
        end
        @option_groups[option] = choices.keys.sort
        selected = @selections[option]
        chosen = selected ? choices.fetch(selected) { raise Error, "Unknown #{option} option #{selected}" } : default
        inst = instance(name, chosen, **params)
        shape = ->(mod) { mod.ports.transform_values { |v| [v.direction, v.type.wire_type] } }
        actual = shape.call(@children.fetch(inst.id))
        alternatives = choices.merge(nil => default).transform_values do |generator|
          raise Error, 'Expected typed instance alternatives' unless generator.is_a?(Class) && generator <= TypedRawComponent
          mod = generator == chosen ? @children.fetch(inst.id) : child_definition(generator, params)
          raise Error, "Incompatible #{option} interface on #{mod.name}" unless shape.call(mod) == actual
          mod
        end
        alternatives.delete(nil)
        @variants[inst.id] = [option, alternatives] unless selected
        inst
      end

      def layer_enabled?(name)
        path = [@active_layer, name].compact.join('.')
        @declared_layers << path
        !@enabled_layers || @enabled_layers.any? { |s| s == path || path.start_with?("#{s}.") || s.start_with?("#{path}.") }
      end

      def layer(name, style: :inline, &block)
        raise Error, "Invalid layer style #{style}" unless %i[inline bind].include?(style)
        return unless layer_enabled?(name)
        path = [@active_layer, name].compact.join('.')
        if @layers[path] && @layers[path] != style
          raise Error, "Conflicting layer #{path}"
        end
        @layers[path] = style
        previous, @active_layer = @active_layer, path
        parent, @current = @current, []
        begin
          instance_exec(&block)
          parent << {op: :layer, name: name, body: @current, loc: origin} unless @current.empty?
        ensure
          @current, @active_layer = parent, previous
        end
      end

      def check_statements
        checks.map do |event|
          stmt = event.reject { |key, _| key == :layer }
          event[:layer].to_s.split('.').reverse_each do |name|
            stmt = {op: :layer, name: name, body: [stmt], loc: event[:loc]}
          end
          stmt
        end
      end

      def attach(*signals)
        raise Error, 'Attach requires at least two analog ports' unless signals.length >= 2
        raise Error, 'Attach requires equal width analog signals' unless signals.all? { |v| owned(v).type.kind == :analog && v.width == signals.first.width }
        @special << :analog
        @current << {op: :attach, args: signals.map(&:id), loc: origin}
        nil
      end

      def probe(value, name: unique('probe'), writable: false, layer: nil)
        type = probe_type(owned(value).type, writable: writable, layer: layer)
        target = wire(name, type)
        define_probe(target, value)
      end

      def define_probe(target, value)
        owned(target)
        owned(value)
        raise Error, 'Expected a probe destination' unless target.type.probe?
        raise Error, 'A probe definition cannot be conditional' unless @branches.empty?
        ty = target.type.element
        check_types(ty, value.type)
        raise Error, 'Probe widths must agree' unless ty.width == value.width
        writable = target.type.kind == :rw_probe
        @special << :rw_probe if writable
        ref = add(target.type, op: :probe, arg: value.id, writable: writable)
        record_driver(target, ref.id)
        @current << {op: :define, dst: target.id, src: ref.id, loc: origin}
        target
      end

      def read_probe(reference)
        type = owned(reference).type
        raise Error, 'Expected a probe to read' unless type.probe?
        add(type.element, op: :read_probe, arg: reference.id)
      end

      def force(reference, value, enable: true, clock: nil, initial: false)
        data = coerce_value(value, owned(reference).type.element, exact: true)
        control_probe(:force, reference, enable, clock, initial, value: data.id)
      end

      def release(reference, enable: true, clock: nil, initial: false)
        control_probe(:release, reference, enable, clock, initial)
      end

      def force_initial(reference, value) = force(reference, value, initial: true)
      def release_initial(reference) = release(reference, initial: true)

      def control_probe(op, reference, enable, clk, initial, **data)
        raise Error, 'A force or release requires an RWProbe' unless owned(reference).type.kind == :rw_probe
        @special << :force
        if initial
          raise Error, 'An initial force or release must be unconditional' unless @branches.empty? && !clk && enable.equal?(true)
        else
          data.merge!(enable: guarded(enable).id, clock: owned(clk || clock).id)
        end
        @current << {op: op, probe: reference.id, loc: origin, **data}
        nil
      end

      def property_object(name, class_name, **fields)
        raise Error, 'An object must have fields' if fields.empty?
        @objects << {name: name, class: class_name, fields: fields.transform_values { |v| property(v) }}
        {kind: :reference, name: name, class: class_name}.freeze
      end

      def property_path(signal)
        {kind: :path, value: "OMReferenceTarget:~#{name}|#{name}>#{signal_name(signal)}"}.freeze
      end

      def property(value)
        case value
        when Integer then {kind: :integer, value: value.to_s}
        when Float then {kind: :double, value: value}
        when String then {kind: :string, value: value}
        when true, false then {kind: :bool, value: value}
        when Array then {kind: :list, items: value.map { |v| property(v) }}
        when Hash
          raise Error, 'Expected object reference or property path' unless %i[reference path].include?(value[:kind])
          value
        else raise Error, "Unsupported property #{value.class}"
        end
      end

      def signal_name(signal)
        item = @items.fetch(owned(signal).id)
        unless %i[input output node wire reg memory instance].include?(item[:op])
          raise Error, 'Name an expression before annotating it'
        end
        item.fetch(:name)
      end

      def dont_touch(signal)
        @annotations << {kind: :dont_touch, signal: signal_name(signal)}
        signal
      end

      def attribute(signal, value)
        @annotations << {kind: :attribute, signal: signal_name(signal), value: value}
        signal
      end

      def inline_module = @annotations << {kind: :inline}
      def flatten_module = @annotations << {kind: :flatten}
      def no_dedup = @annotations << {kind: :no_dedup}
    end
  end
end
