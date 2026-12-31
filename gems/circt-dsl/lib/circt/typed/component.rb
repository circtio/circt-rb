# frozen_string_literal: true

module CIRCT
  module Typed
    class Definition
      def compile(monitors: nil, clocks: nil)
        raise Unsupported, 'Compilation is unavailable in the minimal Ruby runtime' unless defined?(CIRCT::NativeCore)
        graph = native_graph(monitors: monitors)
        clocks.concat(ClockHarness.attach(graph)) if clocks
        generated = CIRCT::NativeCore.request('build', graph)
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

      def public_module(value = true)
        @public_module = !!value
      end

      def public_module?
        return @public_module if defined?(@public_module)
        superclass.respond_to?(:public_module?) && superclass.public_module?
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

      def flat_io(type, prefix: '')
        loc = caller_locations(1, 1).first
        declarations << [:flat_io, nil, type, {prefix: prefix}, [loc.path, loc.lineno]]
      end

      def behavior(&block)
        raise Typed::Error, 'Expected a hardware generation block' unless block
        blocks << block
      end

      def elaborate(top_name: nil, choices: {}, layers: nil, **parameters)
        Typed::Definition.new(self, parameters, top_name: top_name, choices: choices, layers: layers)
      end

      def to_circt_design(top_name: nil, parameters: {}, fresh: false, choices: {}, layers: nil)
        # Always run generators, including mutable Ruby closures, before
        # letting the native core look up a verified compilation.
        elaborate(top_name: top_name, choices: choices, layers: layers, **parameters).compile
      end

      def export(target, top_name: nil, parameters: {}, choices: {}, layers: nil)
        elaborate(top_name: top_name, choices: choices, layers: layers, **parameters).export(target).fetch('text')
      end

      def prove(bound:, top_name: nil, parameters: {}, choices: {}, layers: nil)
        dut = elaborate(top_name: top_name, choices: choices, layers: layers, **parameters)
        Typed::Proof.new(dut.export(:bmc, bound: bound))
      end

      def to_firrtl(**options) = export(:firrtl, **options)
      def to_mlir_hierarchy(**options) = to_circt_design(**options).mlir

      def to_verilog(extra_args: [], **options)
        return export(:system_verilog, **options) if extra_args.empty?
        RHDL::Codegen.verilog_from_mlir(export(:verilog_mlir, **options), extra_args: extra_args)
      end
      alias to_verilog_hierarchy to_verilog
    end

    attr_reader :definition, :cycle, :name

    def initialize(name = nil, choices: {}, layers: nil, **parameters)
      definition = self.class.elaborate(choices: choices, layers: layers, **parameters)
      initialize_definition(name || definition.name, definition)
    end

    def self.from_definition(definition)
      raise Typed::Error, 'Expected a definition of this generator' unless definition.klass == self
      allocate.tap { |dut| dut.send(:initialize_definition, definition.name, definition) }
    end

    def initialize_definition(name, definition)
      @name, @definition = name, definition
      @definition.require_simulation!(:ruby)
      @frame = Typed::Frame.new(@definition)
      @cycle = 0
    end

    private :initialize_definition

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
    def commit = sample(true)
    def propagate = sample(true)

    def sample(commit)
      check_deadline if commit
      changes, events = [], []
      @frame.sample(commit, changes, events)
      changes.each(&:call)
      @frame.clear
      @cycle += 1 if commit
      @waves&.capture(self)
      process_events(events)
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
