# frozen_string_literal: true

require 'json'
require_relative 'host'
require_relative 'source_map'
require_relative 'typed_view'
require_relative 'native_builder'

module RHDL
  module Codegen
    module CIRCT
      # An immutable verified translation unit. A selected hierarchy and its
      # backend-specific projections share the same unmodified bytecode.
      class Design
        # Reuse a verified design across consumers only when re-elaboration
        # produced identical FIRRTL, bindings and source selections. Never
        # cache by class alone: DSL blocks can close over mutable state.
        MAX_ENTRIES = 16
        MAX_CACHE_BYTES = 8 * 1024 * 1024
        @cache = {}
        @cache_bytes = 0
        @cache_lock = Mutex.new
        # Flat views are immutable. The registry must not keep a discarded
        # design alive or confuse an independently constructed graph for one.
        PROJECTIONS = ObjectSpace::WeakMap.new
        PROJECTION_LOCK = Mutex.new
        private_constant :PROJECTIONS, :PROJECTION_LOCK
        PROFILE = 'hw-comb-seq-1'
        private_class_method :new

        attr_reader :mlir, :top_mlir, :fingerprint, :source_map, :component_names, :provenance,
                    :external_state_modules, :bytecode, :top_name

        # A verified library can have several independent roots. Preserve
        # its typed definitions for inspection without inventing a top or
        # asking an assembly reader to interpret an already verified unit.
        class TopSelectionError < ArgumentError
          def initialize(source, definitions, missing: nil, roots: [])
            super(missing ? "Unknown CIRCT top #{missing}" : "Expected a single top module, candidates [#{roots.sort.join(', ')}]")
            @missing = missing
            @source = source
            @definitions = definitions
          end

          def report
            report = ImportResult.from_library(@source, @definitions)
            if @missing
              report.diagnostics << Diagnostic.new(
                severity: :error, message: "Top module '#{@missing}' not found in CIRCT package", op: 'import.closure'
              )
            end
            report
          end
        end

        # Only backend projections of verified designs may reach the runtime.
        def self.runtime_module(input)
          return input.flat if input.is_a?(self)
          return input if PROJECTION_LOCK.synchronize { PROJECTIONS.key?(input) }

          raise ArgumentError, 'Expected a compiled design or its verified flat projection'
        end

        # A verified library may contain multiple roots or explicitly
        # declared external modules. Only a complete closure is executable.
        def self.import_mlir(text, top: nil, strict: true)
          begin
            design = from_mlir(text, top: top)
          rescue TopSelectionError => library
            return [library.report, nil]
          end
          report = ImportResult.from_design(design)
          return [report, nil] if design.hierarchy.values.any?(&:external?)

          [report, design]
        end

        def self.from_firrtl(text, top: nil, files: [], allow_latches: false)
          provenance = { 'frontend' => 'firrtl', 'lowering' => 'firrtl', 'allow_latches' => allow_latches }
          raise ArgumentError, 'Expected FIRRTL source text' unless text.is_a?(String)

          # Interactive definitions such as (irb) have no file on disk.
          sources = files.select { |path| File.file?(path) }.to_h do |path|
            [path, Digest::SHA256.file(path).hexdigest]
          end
          design = allocate
          design.send(:initialize_verified, nil, top, nil, nil, firrtl: text.dup.freeze,
                      sources: sources, provenance: provenance)
          design
        end

        def self.from_mlir(text, top: nil, emission: nil, hints: nil)
          design = allocate
          design.send(:initialize_verified, text, top, emission, hints)
          design
        end

        # The wrapper generator sees the exact ports of each imported HW
        # module. The native linker owns its definition and checks the
        # signature again when it links the new FIRRTL wrapper to bytecode.
        def wrap(component, bindings:, top_name: nil, parameters: {})
          interfaces = {}
          children = bindings.transform_keys(&:to_sym).transform_values do |symbol|
            symbol = symbol.to_s
            dependency = definitions.fetch(symbol) { raise ArgumentError, "Unknown wrapper dependency #{symbol}" }
            interfaces[symbol] ||= imported_interface(dependency)
          end
          wrapper = component.elaborate(top_name: top_name, bindings: children, **parameters)
          # Only the wrapper body is sent to the linker. Never let a local
          # child silently resolve to an unrelated imported module by name.
          wrapper.children.each do |id, child|
            name = wrapper.items.fetch(id).fetch(:name)
            next if children[name].equal?(child)

            raise ArgumentError, "Unbound wrapper instance #{name}. Bind it to an imported module."
          end
          graph = wrapper.native_graph
          instances = graph.fetch(:modules).last.fetch(:items).select { |i| i[:op] == :instance }
          unless instances.any? { |inst| inst[:module] == self.top_name }
            raise ArgumentError, "Wrapper must instantiate imported top #{self.top_name}"
          end
          request = NativeBuilder::Submission.new(graph)
          linked = request.wrap(@native)
          result = self.class.allocate
          result.send(:initialize_verified, linked.fetch('linked'), wrapper.name, nil, @hints,
                      generated: linked.fetch('generated'), sources: @source_files.merge(request.sources),
                      provenance: provenance.merge('wrapper_construction' => linked.fetch('construction')))
          result
        end

        def imported_interface(mod)
          interface = Class.new(::CIRCT::Component)
          interface.external(mod.name)
          mod.ports.each do |port|
            kind = case port.type
                   when '!seq.clock' then interface.clock_type
                   when /\Ai\d+\z/ then interface.uint(port.width)
                   else
                     raise ArgumentError, "Unsupported wrapper port #{mod.name}.#{port.name} of type #{port.type}"
                   end
            direction = { in: :input, out: :output }.fetch(port.direction) do
              raise FrontendError, "Unsupported #{port.direction} port #{mod.name}.#{port.name}"
            end
            interface.public_send(direction, port.name.to_sym, type: kind)
          end
          interface.elaborate(top_name: mod.name)
        end
        private :imported_interface

        def self.compile_instance(component, top_name: nil, fresh: false)
          unless defined?(::CIRCT::Component) && component.is_a?(::CIRCT::Component)
            raise ArgumentError, "Unsupported component for CIRCT compilation: #{component.class}"
          end
          from_definition(component.definition, top_name: top_name, fresh: fresh, snapshot: component.storage_snapshot)
        end

        def self.compile(component, top_name: nil, parameters: {}, fresh: false, memory_data: {}, choices: {}, layers: nil)
          definition = component.elaborate(top_name: top_name, choices: choices, layers: layers,
                                           memory_data: memory_data, **parameters)
          from_definition(definition, fresh: fresh)
        end

        def self.from_definition(definition, top_name: nil, fresh: false, snapshot: nil, monitors: nil, clocks: nil)
          names, external, roots = {}, [], {}
          graph = definition.native_graph(monitors: monitors, top_name: top_name, snapshot: snapshot) do |name, mod|
            names[name] = mod.klass.name.to_s.dup.freeze
            external << name.dup.freeze if mod.klass.external_state?
            roots[name] = mod.klass.instance_variable_get(:@_rhdl_source_root)
          end
          clocks.concat(::CIRCT::Typed::ClockHarness.attach(graph)) if clocks
          request = NativeBuilder::Submission.new(graph, roots)
          result = request.compile
          input = RubyInput.new(graph.fetch(:top), result.fetch('firrtl').freeze, request.sources,
                                result.fetch('latches'), names.freeze, external.freeze)
          fresh ? new(input) : cached_design(input)
        end

        RubyInput = Struct.new(:top, :text, :files, :latches, :names, :external)
        private_constant :RubyInput

        def self.cached_design(input)
          metadata = [input.top, input.names, input.external]
          size = input.text.bytesize
          return new(input) if size > MAX_CACHE_BYTES

          key = [Verifier.identity, Verifier.identity('firtool'), Digest::SHA256.digest(input.text),
                 Digest::SHA256.digest(JSON.generate([input.files, input.latches, metadata]))]
          cached = @cache_lock.synchronize do
            hit = @cache.delete(key)
            @cache[key] = hit if hit
          end
          return cached.first if cached

          design = new(input)
          size += design.mlir.bytesize + design.bytecode.bytesize
          return design if size > MAX_CACHE_BYTES

          @cache_lock.synchronize do
            return @cache[key].first if @cache.key?(key)

            while @cache.size >= MAX_ENTRIES || @cache_bytes + size > MAX_CACHE_BYTES
              @cache_bytes -= @cache.shift.last.last
            end
            @cache[key] = [design, size]
            @cache_bytes += size
          end
          design
        end

        private_class_method :cached_design

        def initialize(input)
          @component_names = input.names
          @external_state_modules = input.external
          initialize_verified(nil, input.top, nil, nil, firrtl: input.text, sources: input.files,
                              provenance: { 'frontend' => 'ruby', 'construction' => NativeBuilder::CONSTRUCTION,
                                            'lowering' => 'firrtl', 'latches' => input.latches })
        end

        # The native design owns the verified graph. Only inspection clients
        # need a Ruby representation of every operation in the input library.
        def definitions
          @view_lock.synchronize { @views[:definitions] ||= Host.definitions(@native.call('definitions')) }
        end

        def top
          typed_modules.last
        end

        def modules
          typed_modules
        end

        def debug_map
          @view_lock.synchronize do
            @views[:debug_map] ||= SourceMap.new(@native.call('source-map', JSON.generate(files: @source_files)))
          end
        end

        def physical_names
          @view_lock.synchronize { @views[:physical_names] ||= JSON.parse(@native.call('physical-names'), freeze: true) }
        end

        def independent_feedback?
          @native.query('feedback-independent')
        end

        # LLHD has event semantics. Only the zero-delay forms the host can
        # prove equivalent are eligible for cycle-based simulation or raising.
        # Preserve the original definitions and source positions for inspection.
        def execution_hierarchy
          all = hierarchy
          @view_lock.synchronize do
            @views[:execution] ||= if all.values.any? { |mod| mod.operations.any? { |op| op.name == 'llhd.sig' } }
                                     source = Host.project(bytecode, all.keys)
                                     normalized = Host.normalize_signals(source)
                                     self.class.from_mlir(normalized, top: top_name).hierarchy
                                   else
                                     all
                                   end
          end
        end

        def typed_modules
          @view_lock.synchronize do
            @views[:modules] ||= begin
              data = JSON.generate({ files: @source_files, hints: @hints }, max_nesting: false)
              modules = JSON.parse(@native.call('modules', data, error: TypedView::Unsupported))
              result = TypedView.decode(modules)
              freeze_graph(result)
              result
            end
          end
        end

        def interface
          @interface
        end

        def operations
          definitions.fetch(top_name).operations
        end

        # Metadata already contains the selected closure in dependency order.
        # Listing it must not materialize every native operation as a Ruby object.
        def hierarchy_names
          @order
        end

        # Direct children of the verified top, keyed by instance name.
        def top_instances
          @view_lock.synchronize do
            @views[:top_instances] ||= JSON.parse(@native.call('top-instances'), freeze: true)
          end
        end

        def hierarchy
          all = definitions
          @view_lock.synchronize { @views[:hierarchy] ||= @order.to_h { |n| [n, all.fetch(n)] }.freeze }
        end

        def executable!
          raise ArgumentError, "Unbound external modules #{@external.join(', ')}" unless @external.empty?

          self
        end

        def synthesized
          JSON.parse(@native.call('synth', error: TypedView::Unsupported))
        end

        def runtime_mlir
          return mlir if @complete

          @view_lock.synchronize do
            @views[:selected] ||= @native.call('project').force_encoding(Encoding::UTF_8).freeze
          end
        end

        def model_key(backend, target: RUBY_PLATFORM, abi: 1, **options)
          @native.call('model-key', JSON.generate(backend: backend.to_s, target: target.to_s, abi: abi, options: options))
        end

        def native_plan(backend:, target:, model_id:)
          executable!
          data = JSON.generate(backend: backend.to_s, target: target.to_s, model_id: model_id)
          @native.call('plan', data, error: TypedView::Unsupported)
        end

        def native_model(backend:, target:, cache: nil, debug: false, **options)
          executable!
          data = JSON.generate(backend: backend.to_s, target: target.to_s, cache: cache && File.expand_path(cache),
                               debug: debug, files: @source_files, options: options)
          @native.call('build-model', data).force_encoding(Encoding::UTF_8)
        end

        def flat(prefix: '')
          return project_flat(prefix) unless prefix.empty?

          @flat_lock.synchronize { @flat[:default] ||= project_flat(prefix) }
        end

        # Backends that preload state must write the storage cell behind a
        # public signal. Only direct aliases preserve that identity.
        def register_driver(path)
          view = flat
          name = path.to_s
          seen = {}
          until seen.key?(name)
            seen[name] = true
            drivers = view.assigns.select { |assign| assign.target.to_s == name }
            if view.regs.any? { |reg| reg.name.to_s == name }
              return name if drivers.empty?

              break
            end
            break unless drivers.one? && drivers.first.expr.is_a?(IR::Signal)

            name = drivers.first.expr.name.to_s
          end
          raise ArgumentError, "Expected a single register driving #{path}, stopped at #{name}"
        end

        def runtime_json(prefix: '', compact_exprs: false)
          RuntimeJSON.dump(flat(prefix: prefix), compact_exprs: compact_exprs)
        end

        def firrtl
          return @firrtl if @firrtl

          executable!
          raise FrontendError, 'No FIRRTL source for an MLIR input. Raise the hardware to Ruby before exporting FIRRTL.'
        end

        private

        def initialize_verified(source, selected, emission, hints, generated: nil, sources: nil, provenance: nil, firrtl: nil)
          @firrtl = firrtl
          @native = compile_native(source, selected, firrtl, provenance)
          metadata = JSON.parse(@native.call('metadata'), freeze: true)
          @bytecode = @native.call('bytecode').freeze
          @fingerprint = metadata.fetch('fingerprint')
          @mlir = @native.call('mlir').force_encoding(Encoding::UTF_8).freeze
          @top_name = metadata.fetch('top')
          @order = metadata.fetch('hierarchy')
          @complete = metadata.fetch('complete')
          @external = metadata.fetch('external')
          @interface = metadata.fetch('ports').map do |p|
            Host::Port.new(p.fetch('name'), p.fetch('direction').to_sym, p.fetch('type'), p.fetch('width')).freeze
          end.freeze
          @views = {}
          @view_lock = Mutex.new
          @source_files = sources || Array(emission&.files).to_h { |file| [file.to_s, Digest::SHA256.file(file).hexdigest] }
          freeze_graph(@source_files)
          @provenance = provenance || (emission&.provenance ? JSON.parse(JSON.generate(emission.provenance)) : {})
          freeze_graph(@provenance)
          provided = hints || emission&.hints
          @hints = JSON.parse(JSON.generate(provided)) if provided
          freeze_graph(@hints) if @hints
          @top_mlir = generated&.freeze || @mlir
          @source_map = if firrtl && (@component_names || @provenance['construction'])
                          (@component_names&.keys || @order).to_h { |name| [name, :generated] }
                        else
                          @order.to_h { |name| [name, generated && name == top_name ? :generated : :source] }
                        end.freeze
          @component_names ||= {}.freeze
          @external_state_modules ||= [].freeze
          @flat = {}
          @flat_lock = Mutex.new
          freeze
        end

        def compile_native(source, selected, firrtl, provenance)
          if firrtl
            latches = provenance['allow_latches'] || !Array(provenance['latches']).empty?
            return NativeCore.compile(:firrtl, firrtl, top: selected, allow_latches: latches)
          end

          NativeCore.compile(:mlir, source, top: selected)
        rescue FrontendError => e
          raise TypedView::Unsupported, e.message if e.message.match?(/\A\S+ \S+ at |combinational cycle through/)

          raise
        rescue InvalidModule => e
          # Only a library inventory needs unselected definitions. Diagnostic
          # handling must not run a different lowering for a failed design.
          raise unless e.message.start_with?('Unknown CIRCT top ', 'Expected a single top module,')

          bytes = Verifier.compile(source).bytecode
          all = Host.read(bytes)
          text = source.b.start_with?("ML\xefR".b) ? Host.project(bytes) : source
          roots = all.values.reject(&:external?).map(&:name) - all.values.flat_map(&:children)
          raise TopSelectionError.new(text, all, missing: (selected unless selected.to_s.empty?), roots: roots)
        end

        def project_flat(prefix)
          executable!
          body = @native.call('flat', JSON.generate(prefix: prefix), error: TypedView::Unsupported)
          mod = TypedView.decode([JSON.parse(body)]).first
          freeze_graph(mod)
          PROJECTION_LOCK.synchronize { PROJECTIONS[mod] = true }
          mod
        end

        def freeze_graph(node)
          return if node.frozen?

          node.freeze
          case node
          when Array then node.each { |value| freeze_graph(value) }
          when Hash then node.each_value { |value| freeze_graph(value) }
          when String, Range then nil
          else
            node.instance_variables.each { |name| freeze_graph(node.instance_variable_get(name)) }
          end
        end
      end
    end
  end
end
