# frozen_string_literal: true

require 'json'
require_relative 'host'
require_relative 'source_map'
require_relative 'typed_view'
require_relative 'firrtl'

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

        # The explicit JSON exporter still accepts hand-built node packages.
        # Select and project them through the same verified module as a design.
        def self.runtime_module(input)
          return input.flat if input.is_a?(self)
          return input if PROJECTION_LOCK.synchronize { PROJECTIONS.key?(input) }

          from_nodes(input).flat
        end

        # Hand-built modules are frontend input, just like elaborated Ruby
        # generators. Preserve the complete library and select the requested
        # top as the final entry, the convention used by compile_entries.
        def self.from_nodes(input, top: nil)
          modules = Array(input.respond_to?(:modules) ? input.modules : input)
          unless !modules.empty? && modules.all? { |mod| mod.is_a?(IR::ModuleOp) }
            raise ArgumentError, "Unsupported CIRCT node package: #{input.class}"
          end
          if input.respond_to?(:success?) && !input.success?
            raise ArgumentError, 'Cannot compile a failed CIRCT import'
          end

          selected = top&.to_s || root_module(modules)&.name&.to_s
          raise ArgumentError, 'Expected a single top module in CIRCT package' unless selected

          roots, others = modules.partition { |mod| mod.name.to_s == selected }
          raise KeyError, "Top module '#{selected}' not found in CIRCT package" if roots.empty?

          entries = (others + roots).map { |mod| [mod, nil, false, nil] }
          compile_entries(entries, fresh: true)
        rescue FrontendError => e
          raise InvalidModule, e.message
        end

        def self.root_module(modules)
          used = modules.flat_map { |mod| mod.instances.map { |inst| inst.module_name.to_s } }.to_set
          roots = modules.reject { |mod| used.include?(mod.name.to_s) }
          roots.first if roots.size == 1
        end
        private_class_method :root_module

        # Keep a report even when the caller requested a partial library or
        # supplied a list of intentionally unbound black boxes. Only verified
        # hardware is eligible for execution and wrapper linking.
        def self.import_mlir(text, top: nil, strict: true, extern_modules: [], &wrapper)
          begin
            design = from_mlir(text, top: top)
          rescue TopSelectionError => library
            return [library.report, nil]
          rescue InvalidModule => error
            raise unless ImportResult.incomplete?(text, error)

            report = ImportResult.compatibility_reader.partial_report(text, error: error, strict: strict, top: top, extern_modules: extern_modules)
            return [report, nil]
          end
          report = ImportResult.from_design(design)
          return [report, nil] if design.hierarchy.values.any?(&:external?)

          [report, wrapper ? design.wrap(&wrapper) : design]
        end

        def self.from_typed_graph(graph)
          generated = NativeBuilder.build(graph)
          load_firrtl(generated.fetch('firrtl'), top: graph.fetch(:top), files: generated.fetch('files'),
                       provenance: { 'frontend' => 'ruby', 'construction' => generated.fetch('construction'), 'lowering' => 'firrtl' })
        end

        # Replaying text preserves generator locations, but only the native
        # builder can attest to how the FIRRTL was constructed.
        def self.from_typed_firrtl(text, top:, files:)
          load_firrtl(text, top: top, files: files, provenance: { 'frontend' => 'firrtl', 'lowering' => 'firrtl' })
        end

        def self.from_firrtl(text, top: nil, allow_latches: false)
          load_firrtl(text, top: top, files: [],
                       provenance: { 'frontend' => 'firrtl', 'lowering' => 'firrtl', 'allow_latches' => allow_latches })
        end

        def self.load_firrtl(text, top:, files:, provenance:)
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
        private_class_method :load_firrtl

        def self.from_mlir(text, top: nil, emission: nil, hints: nil, &wrapper)
          design = allocate
          design.send(:initialize_verified, text, top, emission, hints)
          wrapper ? design.wrap(&wrapper) : design
        end

        def wrap
          wrapper = yield self
          unless wrapper.is_a?(IR::ModuleOp) && wrapper.instances.any? { |inst| inst.module_name.to_s == top_name }
            raise ArgumentError, "Wrapper must instantiate imported top #{top_name}"
          end

          sources = @source_files.dup
          linked = NativeBuilder.wrap(@native, wrapper, sources: sources)
          result = self.class.allocate
          result.send(:initialize_verified, linked.fetch('linked'), wrapper.name, nil, @hints,
                      generated: linked.fetch('generated'), sources: sources,
                      provenance: provenance.merge('wrapper_construction' => linked.fetch('construction')))
          result
        end

        def self.from_instance(component, top_name: nil, fresh: false)
          if defined?(::CIRCT::TypedRawComponent) && component.is_a?(::CIRCT::TypedRawComponent)
            return component.to_circt_design(top_name: top_name, fresh: fresh)
          end
          klass = component.class
          unless klass.respond_to?(:to_circt_design)
            raise ArgumentError, "Unsupported component for CIRCT compilation: #{klass}"
          end

          hierarchy = Elaboration.new(klass, top_name, **Elaboration.capture(component))
          compile_entries(hierarchy.build(fresh: fresh), fresh: fresh)
        end

        def self.compile(component, top_name: nil, parameters: {}, core_mlir_path: nil, fresh: false, memory_data: {})
          hierarchy = Elaboration.new(component, top_name, parameters: parameters, memory_data: memory_data)
          entries = hierarchy.build(fresh: fresh)
          source = hierarchy.imported_source(core_mlir_path) unless fresh
          return new(entries, source: source) if source

          compile_entries(entries, fresh: fresh)
        end

        def self.compile_entries(entries, fresh:)
          input = emit_firrtl(entries)
          fresh ? new(entries, input: input) : cached_design(entries, input)
        end

        # The exact emitted circuit includes clocking, memory images,
        # parameter bindings and the portable source paths. Read the digests
        # before checking the cache so edits that leave the logic unchanged
        # still update the debug map.
        RubyInput = Struct.new(:text, :files, :latches)
        private_constant :RubyInput

        def self.emit_firrtl(entries)
          modules = entries.map(&:first)
          roots = entries.to_h { |mod, _, _, root| [mod.name.to_s, root] }
          files = {}
          latches = []
          text = FIRRTL.generate_hierarchy(modules, top_name: modules.last.name, sources: files,
                                           roots: roots, latches: latches)
          RubyInput.new(text.freeze, files, latches.freeze)
        end

        def self.cached_design(entries, input)
          metadata = entries.map { |_, name, external| [name, external] }
          size = input.text.bytesize
          return new(entries, input: input) if size > MAX_CACHE_BYTES

          key = [Verifier.identity, Verifier.identity('firtool'), Digest::SHA256.digest(input.text),
                 Digest::SHA256.digest(JSON.generate([input.files, input.latches, metadata]))]
          cached = @cache_lock.synchronize do
            hit = @cache.delete(key)
            @cache[key] = hit if hit
          end
          return cached.first if cached

          design = new(entries, input: input)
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

        private_class_method :compile_entries, :cached_design, :emit_firrtl

        def initialize(entries, source: nil, input: nil)
          elaborated = entries.map(&:first)
          @component_names = entries.to_h { |mod, class_name| [mod.name.to_s, class_name] }.freeze
          @external_state_modules = entries.filter_map do |mod, _, external|
            mod.name.to_s if external
          end.freeze
          if source
            initialize_verified(source, elaborated.last.name, nil, nil)
            return
          end

          initialize_verified(nil, elaborated.last.name, nil, nil, firrtl: input.text, sources: input.files,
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

        def runtime_json(prefix: '', compact_exprs: false)
          RuntimeJSON.dump(flat(prefix: prefix), compact_exprs: compact_exprs)
        end

        def firrtl
          return @firrtl if @firrtl

          # A typed projection of an external declaration has no drivers.
          # Treating it like a Ruby module would silently tie its outputs low.
          executable!
          FIRRTL.generate_hierarchy(modules, top_name: top.name)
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

        # Each definition is elaborated once for a complete parameter binding.
        # Assign symbols after discovery to keep names independent of which
        # specialization happened to be encountered first.
        class Elaboration
          Definition = Struct.new(:component, :parameters, :children, :name, :memory_data)

          # Capture declared instances only. A simulation may also have
          # helper objects that are not part of the hardware hierarchy.
          def self.capture(instance)
            klass = instance.class
            parameters = instance.parameter_values
            memories = instance.instance_variable_get(:@_memory_arrays) || {}
            children = instance.instance_variable_get(:@subcomponents) || {}
            bindings = {}
            klass._instance_defs.each do |decl|
              name = decl.fetch(:name)
              bindings[name] = capture(children.fetch(name)) if children.key?(name)
            end
            { parameters: parameters, memory_data: memories.transform_values(&:dup), child_bindings: bindings }
          end

          def initialize(component, top_name, **bindings)
            @definitions = {}
            @active = {}
            @root = visit(component, top_name, **bindings)
            NativeBuilder.specialize(@definitions.values, @root)
          end

          # Reuse requires the exact file and unchanged declarations for
          # every reachable child. CIRCT selects symbols and prints the
          # complete scope, including aliases and attributes on the module.
          def imported_source(path)
            return unless path && File.file?(path)

            digests = @definitions.values.map do |definition|
              return if definition.memory_data.any?

              definition.component.imported_circt_source_digest(top_name: definition.name,
                                                                parameters: definition.parameters)
            end.uniq
            return unless digests.length == 1 && digests.first

            input = File.binread(path)
            return unless Digest::SHA256.hexdigest(input) == digests.first

            original = Design.from_mlir(input, top: @root.name)
            names = @definitions.values.map(&:name)
            return unless original.hierarchy.keys.sort == names.sort
            return if original.hierarchy.values.any? { |mod| mod.operations.any? { |op| op.name.start_with?('llhd.') } }

            Host.project(original.bytecode, names)
          end

          def build(fresh:)
            @modules = {}.compare_by_identity
            @definitions.values.map do |definition|
              component = definition.component
              children = definition.children.transform_values { |child| @modules.fetch(child) }
              args = { top_name: definition.name, parameters: definition.parameters, children: children }
              args[:memory_data] = definition.memory_data if definition.memory_data.any?
              # An image supplied by a live instance supersedes the initial
              # contents of the imported definition.
              mod = unless fresh || definition.memory_data.any?
                      component.cached_imported_circt_module(top_name: definition.name, parameters: definition.parameters)
                    end
              mod ||= component.build_circt_module(**args)
              @modules[definition] = mod = bind_instances(mod, definition)
              behavior = component._behavior_block if component.respond_to?(:_behavior_block)
              external = behavior&.options&.fetch(:external_state, false)
              [mod, component.name.to_s.dup.freeze, external, component.instance_variable_get(:@_rhdl_source_root)]
            end
          end

          private

          def visit(component, name_override = nil, parameters:, memory_data: {}, child_bindings: {})
            binding = component.resolve_codegen_parameters(parameters)
            key = [component, binding, memory_data, child_bindings]
            return @definitions.fetch(key) if @definitions.key?(key)
            raise ArgumentError, "Recursive CIRCT hierarchy at #{component}" if @active[component]

            @active[component] = true
            children = {}
            component._instance_defs.each do |instance|
              name = instance.fetch(:name).to_s
              raise ArgumentError, "Duplicate instance #{component}.#{name}" if children.key?(name)

              args = child_bindings.fetch(instance.fetch(:name)) do
                { parameters: component.resolve_child_parameters(instance, binding) }
              end
              children[name] = visit(instance.fetch(:component_class), **args)
            end
            @active.delete(component)
            name = name_override&.to_s || component.verilog_module_name
            @definitions[key] = Definition.new(component, binding, children, name.dup, memory_data)
          end

          def bind_instances(mod, definition)
            return mod if mod.instances.empty?

            instances = mod.instances.map do |instance|
              child = definition.children[instance.name.to_s]
              # Imported instance names may have been escaped in the Ruby DSL.
              child ||= definition.children.values.find { |item| item.name == instance.module_name.to_s }
              raise ArgumentError, "Unknown instance #{mod.name}.#{instance.name}" unless child

              target = @modules.fetch(child)
              IR::Instance.new(name: instance.name, module_name: target.name, connections: instance.connections,
                               parameters: target.parameters)
            end
            mod.with(instances: instances)
          end
        end
        private_constant :Elaboration
      end
    end
  end
end
