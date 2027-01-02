# frozen_string_literal: true

module CIRCT
  module Typed
    # Class declarations capture the spelling and source location. Dimensions,
    # defaults and parameters belong to a particular specialization.
    class Bindings
      include Types
      attr_reader :params

      def initialize(parameters, given, &lookup)
        @lookup = lookup
        given = given.transform_keys(&:to_sym)
        unknown = given.keys - parameters.keys
        raise Error, "Unknown parameters #{unknown.join(', ')}" unless unknown.empty?

        @params = parameters.reject { |_, value| value.is_a?(Proc) }.merge(given)
        @params.transform_values! { |v| copy(v) }
        @params.each { |key, value| instance_variable_set(:"@#{key}", value) }
        parameters.each do |key, default|
          next if @params.key?(key)
          @params[key] = copy(instance_exec(&default))
          instance_variable_set(:"@#{key}", @params[key])
        end
        @params.freeze
      end

      # Type lambdas can reuse prior declarations, including during
      # source inspection where the generator itself has not run.
      def [](key)
        return @lookup.call(key) if @lookup
        (@declarations || {}).fetch(key.to_sym) { raise Error, "Unknown declaration #{key}" }
      end

      def register(declaration, type)
        return if @lookup || !declaration.name
        @declarations ||= {}
        @declarations[declaration.name] ||= Declaration.new(declaration.kind, declaration.name, type, type.width)
      end

      def param(key) = @params.fetch(key.to_sym) { raise Error, "Unknown parameter #{key}" }

      def method_missing(key, *args, &block)
        return @params[key] if args.empty? && !block && @params.key?(key)
        super
      end

      def respond_to_missing?(key, priv = false) = @params.key?(key) || super

      def default(expr, width)
        return expr unless expr.is_a?(Proc)
        args = case expr.arity
               when 0 then []
               when 1 then [width]
               else [width, @params]
               end
        instance_exec(*args, &expr)
      end

      private

      def copy(value)
        case value
        when String then value.dup
        when Array then value.map { |item| copy(item) }
        when Hash then value.transform_values { |item| copy(item) }
        else value
        end
      end
    end

    Declaration = Struct.new(:kind, :name, :type, :width, :options, :loc) do
      def resolve(context)
        ty = type.is_a?(Proc) ? context.instance_exec(&type) : type
        bits = case width
               when Symbol then context.param(width)
               when Proc then context.instance_exec(&width)
               else width
               end
        case ty
        when nil, :uint then ty = context.uint(bits || 1)
        when :sint then ty = context.sint(bits || 1)
        when :bool then ty = context.bool
        when :clock then ty = context.clock_type
        when :reset then ty = context.reset_type
        when :async_reset then ty = context.async_reset
        end
        raise Error, "Expected hardware type for #{name}" unless ty.is_a?(Type)

        ty = ty.resolve(context)
        ty = ty.with(width: bits) if bits && !ty.width && %i[uint sint].include?(ty.kind)
        raise Error, "Conflicting width #{bits} for #{name} (#{ty.inspect})" if bits && bits != ty.width
        context.register(self, ty) if context.is_a?(Bindings)
        ty
      rescue Error => e
        raise e.class, "#{e.message} at #{loc.join(':')}", e.backtrace
      end
    end
  end
end

module RHDL
  module DSL
    module Ports
      extend RHDL::Support::Concern

      PortDef = Struct.new(:name, :direction, :width, :default)
      SignalDef = Struct.new(:name, :width)

      class_methods do
        def inherited_list(key, empty)
          superclass.respond_to?(key) ? superclass.public_send(key).dup : empty
        end

        def parameters = (@parameters ||= inherited_list(:parameters, {}))
        def declarations = (@declarations ||= inherited_list(:declarations, []))
        alias _parameter_defs parameters

        def parameter(key, default:)
          parameters[key.to_sym] = default
        end

        def bind(given, &lookup)
          known = parameters
          unless (given.keys - known.keys).empty?
            # An explicit initializer may accept host-only configuration.
            # A catch-all **kwargs must not suppress parameter diagnostics.
            named = instance_method(:initialize).parameters.filter_map { |kind, key| key if %i[key keyreq].include?(kind) }
            known = known.merge(given.slice(*named))
          end
          CIRCT::Typed::Bindings.new(known, given, &lookup)
        end

        def resolve_child_parameters(instance, parent)
          instance.fetch(:parameters, {}).transform_values do |value|
            value.is_a?(Symbol) ? parent.fetch(value, value) : value
          end
        end

        %i[input output io wire reg].each do |kind|
          define_method(kind) do |name = nil, positional = nil, **options|
            # Disambiguate before consuming any options. A physical signal
            # can itself be named type or width.
            return port(name || options) if kind == :wire && (name.is_a?(Hash) || name.nil?)
            raise CIRCT::Typed::Error, "Expected a #{kind} name" unless name.respond_to?(:to_sym)
            declare(kind, name.to_sym, positional, **options)
          end
        end

        def flat_io(type, prefix: '')
          declare(:flat_io, nil, type, prefix: prefix)
        end

        def declare(kind, name, positional = nil, type: nil, width: nil, **options)
          loc = caller_locations(1, 8).find { |frame| !frame.path.start_with?(File.dirname(__FILE__)) }
          if positional && type
            raise CIRCT::Typed::Error, "Duplicate hardware type for #{name} at #{loc.path}:#{loc.lineno}"
          end
          declarations << CIRCT::Typed::Declaration.new(
            kind, name, type || positional, width, options.freeze, [loc.path, loc.lineno]
          ).freeze
        end

        # Visit ports and internal declarations in order, even when inspecting
        # just one kind. A later type lambda may depend on any earlier pin.
        def each_declaration(context, root: true, origin: nil)
          if clocked?
            reset = reset_kind || (root ? bool : reset_type)
            {clock: clock_type, reset: reset}.each do |name, type|
              decl = CIRCT::Typed::Declaration.new(:input, name, type, nil, {}, origin)
              yield decl, decl.resolve(context)
            end
          end
          declarations.each { |decl| yield decl, decl.resolve(context) }
        end

        # The source inspector can list pins without running behavior blocks.
        # This is a projection of the declarations, never a second registry.
        def component_port_defs(params = {})
          pins = {}
          each_declaration(bind(params)) do |decl, type|
            next unless %i[input output io flat_io].include?(decl.kind)
            type = type.passive if %i[input output].include?(decl.kind)
            type.each_leaf do |path, field, flipped|
              name = if decl.kind == :flat_io
                       :"#{decl.options[:prefix]}#{path.join('_')}"
                     else
                       [decl.name, *path].join('_').to_sym
                     end
              input = (decl.kind == :input) ^ flipped
              pins[name] ||= { name: name, direction: input ? :in : :out, width: field.width, default: decl.options[:default] }
            end
          end
          pins.values
        end

        alias _port_defs component_port_defs

        def _signal_defs(params = {})
          signals = {}
          each_declaration(bind(params)) do |decl, type|
            next unless %i[wire reg].include?(decl.kind)
            signals[decl.name] ||= {name: decl.name, width: type.width}
          end
          signals.values
        end

        def _ports(params = {})
          component_port_defs(params).map { |p| PortDef.new(p[:name], p[:direction], p[:width], p[:default]) }
        end

        def _signals(params = {})
          _signal_defs(params).map { |s| SignalDef.new(s[:name], s[:width]) }
        end
      end
    end
  end
end
