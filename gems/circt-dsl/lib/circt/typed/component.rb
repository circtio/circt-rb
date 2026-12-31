# frozen_string_literal: true

module CIRCT
  module Typed
    class Definition
      def compile
        raise Unsupported, 'Compilation is unavailable in the minimal Ruby runtime' unless defined?(CIRCT::NativeCore)
        generated = CIRCT::NativeCore.request('build', native_graph)
        CIRCT::Design.from_typed_firrtl(generated.fetch('firrtl'), top: name, files: generated.fetch('files'))
      end
    end
  end

  # Raw components have only the ports the author declares. A generator can
  # use ordinary Ruby loops and conditionals for elaboration-time decisions.
  class TypedRawComponent
    extend Typed::Types
    include Typed::PortAccess

    class << self
      def clocked? = false
      def clock = clock_type
      def reset = reset_type

      def parameters = (@parameters ||= inherited_list(:parameters, {}))
      def declarations = (@declarations ||= inherited_list(:declarations, []))
      def blocks = (@blocks ||= inherited_list(:blocks, []))

      def inherited_list(key, empty)
        superclass.respond_to?(key) ? superclass.public_send(key).dup : empty
      end

      def module_name(value = nil)
        @module_name = value.to_s if value
        @module_name || name&.split('::')&.last || 'Anonymous'
      end

      def parameter(key, default:)
        raise Typed::Error, "Duplicate parameter #{key}" if parameters.key?(key.to_sym)
        parameters[key.to_sym] = default
      end

      %i[input output io wire reg].each do |kind|
        define_method(kind) do |name, type, **options|
          loc = caller_locations(1, 1).first
          declarations << [kind, name, type, options, [loc.path, loc.lineno]]
        end
      end

      def behavior(&block)
        raise Typed::Error, 'Expected a hardware generation block' unless block
        blocks << block
      end

      def elaborate(top_name: nil, **parameters)
        Typed::Definition.new(self, parameters, top_name: top_name)
      end

      def to_circt_design(top_name: nil, parameters: {}, fresh: false)
        # Always run generators, including mutable Ruby closures, before
        # letting the native core look up a verified compilation.
        elaborate(top_name: top_name, **parameters).compile
      end

      def to_firrtl(**options) = to_circt_design(**options).firrtl
      def to_mlir_hierarchy(**options) = to_circt_design(**options).mlir

      def to_verilog(top_name: nil, parameters: {}, extra_args: [])
        design = to_circt_design(top_name: top_name, parameters: parameters)
        RHDL::Codegen.verilog_from_mlir(design.mlir, extra_args: extra_args)
      end
      alias to_verilog_hierarchy to_verilog
    end

    attr_reader :definition, :cycle, :name

    def initialize(name = nil, **parameters)
      @name = name || self.class.module_name
      @definition = self.class.elaborate(**parameters)
      @frame = Typed::Frame.new(@definition)
      @cycle = 0
    end

    def backend = :ruby
    def parameter_values = @definition.params

    def to_circt_design(top_name: nil, fresh: false)
      return @definition.compile if !top_name || top_name.to_s == @definition.name
      self.class.to_circt_design(top_name: top_name, parameters: parameter_values, fresh: fresh)
    end

    def write_leaf(port, path, value)
      @frame.inputs[[port.id, *path]] = value
      @frame.clear
    end

    def read_leaf(port, path) = @frame.read(port.id, path)

    def evaluate = sample(false)

    def commit
      sample(true)
      @cycle += 1
      self
    end

    def propagate = sample(true)

    def sample(commit)
      changes = []
      @frame.sample(commit, changes)
      changes.each(&:call)
      @frame.clear
      self
    end
  end

  # Top-level reset is synchronous by default. Child resets are inferred
  # from the context unless the generator requests a specific kind.
  class TypedComponent < TypedRawComponent
    class << self
      def clocked? = true
      def reset_kind
        return @reset_kind if @reset_kind
        superclass.reset_kind if superclass.respond_to?(:reset_kind)
      end

      def require_reset(kind)
        @reset_kind = { sync: bool, async: async_reset }.fetch(kind)
      end
    end
  end
end
