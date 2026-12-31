# frozen_string_literal: true

require 'digest/sha2'
require 'fileutils'
require 'set'
require_relative 'raise/hardware'

module RHDL
  module Codegen
    module CIRCT
      class RaiseResult
        attr_reader :files_written, :diagnostics

        def initialize(files_written:, diagnostics: [])
          @files_written = files_written
          @diagnostics = diagnostics
        end

        def success?
          @diagnostics.none? { |d| d.severity.to_s == 'error' }
        end
      end

      class SourceResult
        attr_reader :sources, :diagnostics, :modules

        def initialize(sources:, diagnostics: [], modules: [])
          @sources = sources
          @diagnostics = diagnostics
          @modules = modules
        end

        def success?
          @diagnostics.none? { |d| d.severity.to_s == 'error' }
        end
      end

      class ComponentResult
        attr_reader :components, :namespace, :diagnostics

        def initialize(components:, namespace:, diagnostics: [])
          @components = components
          @namespace = namespace
          @diagnostics = diagnostics
        end

        def success?
          @diagnostics.none? { |d| d.severity.to_s == 'error' }
        end
      end

      class FormatResult
        attr_reader :diagnostics

        def initialize(diagnostics: [])
          @diagnostics = diagnostics
        end

        def success?
          @diagnostics.none? { |d| d.severity.to_s == 'error' }
        end
      end

      module Raise
        module_function

        MAX_EMITTED_LINE_LENGTH = 100

        # Raise CIRCT nodes/MLIR into in-memory Ruby DSL source strings.
        # Returns {module_name => ruby_source}.
        def to_sources(nodes_or_mlir, top: nil, strict: false)
          if defined?(Source::Report) && nodes_or_mlir.is_a?(Source::Report)
            return from_source_report(nodes_or_mlir, top)
          end

          modules, diagnostics = resolve_modules_and_diagnostics(nodes_or_mlir, top: top, strict: strict)
          sources = {}

          # Class and identifier conversion is lossy. Detect ambiguity before
          # writing files or loading classes into a caller's namespace.
          conflicts = name_conflicts(modules, 'module', diagnostics) { |name| camelize(name) }
          modules.each do |mod|
            conflicts |= name_conflicts(mod.instances, "#{mod.name} instance", diagnostics) { |name| sanitize_name(name) }
            conflicts |= name_conflicts(mod.ports, "#{mod.name} port", diagnostics) { |name| sanitize_name(name) }
          end
          if conflicts
            return SourceResult.new(sources: {}, diagnostics: diagnostics, modules: modules)
          end

          modules.each do |mod|
            class_name = camelize(mod.name)
            sources[mod.name.to_s] = ComponentEmitter.new(mod).emit(class_name, diagnostics, strict: strict)
          end

          append_missing_top_error(modules, diagnostics, top)
          SourceResult.new(sources: sources, diagnostics: diagnostics, modules: modules)
        end

        def from_source_report(report, top)
          sources = report.sources
          diagnostics = report.diagnostics.dup
          if top && report.top != top.to_s
            diagnostics << Diagnostic.new(severity: :error, op: 'raise.top',
                                          message: "Expected source top #{report.top}, got #{top}")
          end
          sources.keys.group_by { |name| camelize(name) }.each do |target, names|
            next if names.one?

            diagnostics << Diagnostic.new(severity: :error, op: 'raise.name',
                                          message: "#{names.join(', ')} map to the same Ruby class #{target}")
          end
          sources = {} if diagnostics.any? { |d| d.severity.to_s == 'error' }
          SourceResult.new(sources: sources, diagnostics: diagnostics)
        end
        private_class_method :from_source_report

        def name_conflicts(definitions, scope, diagnostics)
          collisions = definitions.group_by { |item| yield(item.name) }.select { |_name, group| group.length > 1 }
          collisions.each do |target, group|
            names = group.map(&:name).join(', ')
            diagnostics << Diagnostic.new(severity: :error, op: 'raise.name',
                                          message: "#{scope} names #{names} map to the same Ruby name #{target}")
          end
          !collisions.empty?
        end
        private_class_method :name_conflicts

        def to_dsl(nodes_or_mlir, out_dir:, top: nil, strict: false, format: false)
          source_result = to_sources(nodes_or_mlir, top: top, strict: strict)

          FileUtils.mkdir_p(out_dir)
          files_written = []

          source_result.sources.each do |module_name, ruby|
            out_path = File.join(out_dir, "#{underscore(module_name)}.rb")
            File.write(out_path, ruby)
            files_written << out_path
          end

          if format
            format_result = format_output_dir(out_dir)
            source_result.diagnostics.concat(format_result.diagnostics)
          end

          RaiseResult.new(files_written: files_written, diagnostics: source_result.diagnostics.dup)
        end

        def format_output_dir(out_dir)
          diagnostics = []
          format_generated_output_dir(out_dir, diagnostics)
          FormatResult.new(diagnostics: diagnostics)
        end

        # Raise CIRCT nodes/MLIR into loaded Ruby DSL component classes.
        # Returns {module_name => component_class}.
        def to_components(nodes_or_mlir, namespace: Module.new, top: nil, strict: false)
          source_result = to_sources(nodes_or_mlir, top: top, strict: strict)
          diagnostics = source_result.diagnostics.dup
          # Diagnostics can describe a partial source projection. Never load
          # those definitions into a caller's namespace for a strict import.
          if strict && !source_result.success?
            return ComponentResult.new(components: {}, namespace: namespace, diagnostics: diagnostics)
          end

          # Keep one identity for the entire translation unit. Snippets of
          # assembly can depend on file-scoped aliases and attributes.
          source = nodes_or_mlir.is_a?(Design) ? nodes_or_mlir.mlir : nodes_or_mlir
          if source_result.success? && source.is_a?(String) && !ImportResult.historical?(source)
            source_digest = Digest::SHA256.hexdigest(source).freeze
          end

          # Only publish completed components to the caller. A failed strict
          # conversion must not delete or replace existing constants.
          destination = namespace
          namespace = Module.new if strict
          components = {}
          module_by_name = source_result.modules.each_with_object({}) { |mod, memo| memo[mod.name.to_s] = mod }

          pending = source_result.sources.map do |module_name, ruby|
            { module_name: module_name, ruby: ruby, last_error: nil }
          end

          pass_limit = [pending.length + 1, 1].max
          pass = 0
          while pending.any? && pass < pass_limit
            pass += 1
            next_pending = []
            loaded_this_pass = false

            pending.each do |entry|
              module_name = entry[:module_name]
              ruby = entry[:ruby]
              class_name = camelize(module_name)

              begin
                namespace.send(:remove_const, class_name) if namespace.const_defined?(class_name, false)
                path = if defined?(Source::Report) && source.is_a?(Source::Report)
                         "circt_raise/#{underscore(module_name)}.rb"
                       else
                         "(circt_raise/#{module_name}.rb)"
                       end
                namespace.module_eval(ruby, path, 1)
                unless namespace.const_defined?(class_name, false)
                  diagnostics << Diagnostic.new(
                    severity: :error,
                    message: "Raised source for #{module_name} did not define #{class_name}",
                    line: nil,
                    column: nil,
                    op: 'raise.components'
                  )
                  next
                end

                component = namespace.const_get(class_name, false)
                attach_imported_circt_module!(component, module_by_name[module_name], source_digest: source_digest)
                components[module_name] = component
                loaded_this_pass = true
              rescue NameError => e
                next_pending << entry.merge(last_error: e)
              rescue StandardError, ScriptError => e
                diagnostics << Diagnostic.new(
                  severity: :error,
                  message: "Failed loading raised component #{module_name}: #{e.class}: #{e.message}",
                  line: nil,
                  column: nil,
                  op: 'raise.components'
                )
              end
            end

            if next_pending.empty?
              pending = []
              break
            end
            unless loaded_this_pass
              pending = next_pending
              break
            end

            pending = next_pending
          end

          pending.each do |entry|
            e = entry[:last_error]
            msg = if e
                    "Failed loading raised component #{entry[:module_name]} after dependency retries: #{e.class}: #{e.message}"
                  else
                    "Failed loading raised component #{entry[:module_name]} after dependency retries"
                  end
            diagnostics << Diagnostic.new(
              severity: :error,
              message: msg,
              line: nil,
              column: nil,
              op: 'raise.components'
            )
          end

          relink_instance_component_classes!(components)
          components.each_value do |component|
            component.instance_variable_set(:@_circt_import_signature, component.circt_declaration_signature)
          end

          if strict
            if diagnostics.any? { |d| d.severity.to_s == 'error' }
              components.clear
            else
              components.each do |name, klass|
                constant = camelize(name)
                destination.send(:remove_const, constant) if destination.const_defined?(constant, false)
                destination.const_set(constant, klass)
              end
            end
          end
          ComponentResult.new(components: components, namespace: destination, diagnostics: diagnostics)
        end

        def attach_imported_circt_module!(component_class, mod, source_digest: nil)
          return unless component_class && mod

          component_class.instance_variable_set(:@_imported_circt_module, mod)
          component_class.instance_variable_set(:@_imported_circt_digest, source_digest)
          component_class.instance_variable_set(:@_raised_from_imported_circt, true)
        end

        def relink_instance_component_classes!(components)
          return if components.nil? || components.empty?

          components.each_value do |component_class|
            next unless component_class.respond_to?(:_instance_defs)

            component_class._instance_defs.each do |inst_def|
              module_name = inst_def[:module_name].to_s
              replacement = components[module_name]
              next unless replacement

              inst_def[:component_class] = replacement
            end
          end
        end

        # Historical arrow signatures predate the pinned HW dialect. Only a
        # source-generation request for that syntax can use the compatibility
        # reader. A verified module or bytecode is always projected by the host.
        def import_for_raising(input, top:, strict:)
          ImportResult.from_design(Design.from_mlir(input, top: top))
        rescue Design::TopSelectionError => library
          library.report
        rescue ArgumentError => error
          if error.is_a?(InvalidModule) && ImportResult.historical?(input)
            return Import.from_mlir(input, top: top, strict: strict)
          end

          diagnostic = Diagnostic.new(severity: :error, message: error.message, op: 'raise.verify')
          ImportResult.new(modules: [], diagnostics: [diagnostic])
        end

        def resolve_modules_and_diagnostics(input, top: nil, strict: false)
          input = import_for_raising(input, top: top, strict: strict) if input.is_a?(String)
          case input
          when ImportResult
            [input.modules, input.diagnostics.dup]
          when Design
            begin
              [input.typed_modules, []]
            rescue TypedView::Unsupported => e
              [[], [Diagnostic.new(severity: :error, message: e.message, line: nil,
                                   column: nil, op: e.operation || 'raise.typed_view')]]
            end
          when IR::Package
            [input.modules, []]
          when IR::ModuleOp
            [[input], []]
          when Array
            [input, []]
          else
            raise ArgumentError, "Unsupported CIRCT input for raising: #{input.class}"
          end
        end

        def append_missing_top_error(modules, diagnostics, top)
          return unless top
          return if modules.any? { |m| m.name.to_s == top.to_s }

          message = "Top module '#{top}' not found in CIRCT package"
          return if diagnostics.any? { |diagnostic| diagnostic.message == message }

          diagnostics << Diagnostic.new(
            severity: :error,
            message: message,
            line: nil,
            column: nil,
            op: 'raise'
          )
        end

        # Keep the Ruby naming scope local to one component. Typed MLIR views
        # use dotted instance results such as u.y. The RTL may also have a
        # real wire called u_y and one called u_y_2. Reserve all of those
        # spellings before choosing a suffix for an internal signal.
        class ComponentEmitter
          include Raise

          def initialize(mod)
            @mod = mod
            @hardware = Hardware.new(mod)
            @aliases = {}
            ports = mod.ports.map { |port| port.name.to_s }.to_set
            internal = (mod.nets + mod.regs + mod.memories).map { |item| item.name.to_s }
            internal.concat(@hardware.plan.fetch('wires').map { |w| w.fetch('name') })
            groups = (ports.to_a | internal).group_by { |name| Raise.sanitize_name(name) }
            reserved = groups.keys.to_set
            groups.each do |base, group|
              next if group.one?

              keep = group.find { |name| ports.include?(name) } || (group.include?(base) ? base : group.first)
              suffix = 1
              (group - [keep]).each do |name|
                begin
                  suffix += 1
                  label = "#{base}_#{suffix}"
                end while reserved.include?(label)
                @aliases[name] = label
                reserved << label
              end
            end
          end

          def emit(class_name, diagnostics, strict:)
            emit_component(@mod, class_name, diagnostics, strict: strict)
          end

          private

          def sanitize_name(name)
            @aliases.fetch(name.to_s) { super }
          end
        end
        private_constant :ComponentEmitter

        def emit_component(mod, class_name, diagnostics, strict: false)
          hardware = @hardware || Hardware.new(mod)
          dsl_features = hardware.features
          hardware.plan.fetch('warnings').each do |warning|
            diagnostics << Diagnostic.new(severity: :warning, op: 'raise.structure', message: warning)
          end
          base = dsl_features[:sequential] ? 'RHDL::Sim::SequentialComponent' : 'RHDL::Sim::Component'

          lines = []
          lines << '# frozen_string_literal: true'
          lines << ''
          lines << "class #{class_name} < #{base}"
          lines << '  include RHDL::DSL::Behavior' if dsl_features[:behavior]
          lines << '  include RHDL::DSL::Sequential' if dsl_features[:sequential]
          lines << '  include RHDL::DSL::Memory' if dsl_features[:memory]
          lines << '  def self.verilog_module_name'
          lines << "    #{mod.name.to_s.inspect}"
          lines << '  end'
          lines << ''

          emit_module_parameters(lines, mod, diagnostics)

          mod.ports.each do |port|
            width_arg = port.width.to_i == 1 ? '' : ", width: #{port.width.to_i}"
            default_arg = port.direction == :in && !port.default.nil? ? ", default: #{port.default.to_i}" : ''
            lines << "  #{port.direction == :out ? 'output' : 'input'} :#{sanitize_name(port.name)}#{width_arg}#{default_arg}"
          end
          lines << ''

          emit_memory_declarations(lines, mod, hardware.plan)
          emit_internal_wires(lines, mod, extra_wires: hardware.plan.fetch('wires'))
          emit_structure(lines, mod, hardware.plan)
          emit_sequential(lines, mod, hardware, diagnostics, strict: strict) if dsl_features[:sequential]
          emit_behavior(lines, mod, hardware, diagnostics, strict: strict) if hardware.plan.fetch('emit_behavior')

          lines << 'end'
          lines << ''
          lines.join("\n")
        end

        def dsl_features_for_module(mod)
          Hardware.new(mod).features
        end

        def emit_module_parameters(lines, mod, diagnostics)
          params = mod.parameters || {}
          return if params.empty?

          emitted = 0
          params.each do |name, value|
            case value
            when Integer
              lines << "  parameter :#{Raise.sanitize_name(name)}, default: #{value}"
              emitted += 1
            when true, false
              lines << "  parameter :#{Raise.sanitize_name(name)}, default: #{value}"
              emitted += 1
            else
              diagnostics << Diagnostic.new(
                severity: :warning,
                message: "Unsupported module parameter #{name}=#{value.inspect} (#{value.class}) while raising #{mod.name}",
                line: nil,
                column: nil,
                op: 'raise.module_params'
              )
            end
          end

          lines << '' if emitted.positive?
        end

        def emit_memory_declarations(lines, mod, plan)
          count = lines.length
          mod.memories.each do |memory|
            initial = Array(memory.initial_data)
            image = initial.empty? ? '' : ", initial: #{initial.inspect}"
            lines << "  memory :#{sanitize_name(memory.name)}, depth: #{memory.depth.to_i}, width: #{memory.width.to_i}#{image}"
          end
          mod.write_ports.zip(plan.fetch('writes')).each do |port, channels|
            lines << format(
              "  sync_write :%s, clock: :%s, enable: :%s, addr: :%s, data: :%s",
              sanitize_name(port.memory), sanitize_name(port.clock), sanitize_name(channels.fetch('enable')),
              sanitize_name(channels.fetch('address')), sanitize_name(channels.fetch('data'))
            )
          end
          mod.sync_read_ports.zip(plan.fetch('reads')).each do |port, channels|
            read = +"  sync_read :#{sanitize_name(channels.fetch('data'))}, from: :#{sanitize_name(port.memory)},"
            read << " clock: :#{sanitize_name(port.clock)}, addr: :#{sanitize_name(channels.fetch('address'))}"
            read << ", enable: :#{sanitize_name(channels['enable'])}" if channels['enable']
            lines << read
          end
          lines << '' if lines.length > count
        end

        def emit_internal_wires(lines, mod, extra_wires: [])
          port_names = mod.ports.map { |p| sanitize_name(p.name) }.to_set
          seen = Set.new
          internal = (Array(mod.nets) + Array(mod.regs)).map { |n| [sanitize_name(n.name), n.width.to_i] }
          internal.concat(Array(extra_wires).map { |wire| [sanitize_name(wire.fetch('name')), wire.fetch('width')] })

          internal.each do |name, width|
            next if port_names.include?(name)
            next if seen.include?(name)

            width_arg = width == 1 ? '' : ", width: #{width}"
            lines << "  wire :#{name}#{width_arg}"
            seen << name
          end
          lines << '' unless seen.empty?
        end

        def expr_children(expr)
          case expr
          when IR::UnaryOp
            [expr.operand]
          when IR::BinaryOp
            [expr.left, expr.right]
          when IR::Mux
            [expr.condition, expr.when_true, expr.when_false]
          when IR::Concat
            Array(expr.parts)
          when IR::Slice
            [expr.base]
          when IR::Resize
            [expr.expr]
          when IR::Case
            [expr.selector, expr.default, *expr.cases.values]
          when IR::MemoryRead
            [expr.addr]
          else
            []
          end.compact
        end

        def shared_expr_parent_counts(root)
          counts = Hash.new(0)
          seen = Set.new
          stack = [root]

          until stack.empty?
            expr = stack.pop
            next if expr.nil?

            children = expr_children(expr)
            children.each { |child| counts[child.object_id] += 1 }

            oid = expr.object_id
            next if seen.include?(oid)

            seen << oid
            children.each { |child| stack << child }
          end

          counts
        end

        def shared_simple_behavior_expr_key(expr)
          return nil unless expr.is_a?(IR::Slice)
          return nil unless expr.base.is_a?(IR::Signal)

          [
            :slice,
            sanitize_name(expr.base.name),
            expr.base.width.to_i,
            expr.range.begin,
            expr.range.end,
            expr.width.to_i
          ]
        end

        def shared_simple_expr_occurrence_counts(roots)
          counts = Hash.new(0)
          stack = Array(roots).compact.dup
          seen = Set.new

          until stack.empty?
            expr = stack.pop
            oid = expr.object_id
            next if seen.include?(oid)

            seen << oid
            if (key = shared_simple_behavior_expr_key(expr))
              counts[key] += 1
            end
            expr_children(expr).each do |child|
              stack << child unless child.nil?
            end
          end

          counts
        end

        def expr_depth_exceeds?(root, max_depth:)
          stack = [[root, 1]]
          seen = Set.new

          until stack.empty?
            expr, depth = stack.pop
            next if expr.nil?
            return true if depth > max_depth

            oid = expr.object_id
            next if seen.include?(oid)

            seen << oid
            expr_children(expr).each do |child|
              stack << [child, depth + 1] unless child.nil?
            end
          end

          false
        end

        def hoist_shared_behavior_expr(expr, prefix:, shared_simple_counts: nil, shared_simple_hoisted: nil,
                                       shared_simple_locals: nil, shared_simple_prefix: nil)
          counts = shared_expr_parent_counts(expr)
          hoisted = {}
          locals = []
          rewritten = rewrite_expr_with_behavior_locals(
            expr,
            counts: counts,
            hoisted: hoisted,
            locals: locals,
            prefix: sanitize_name(prefix),
            shared_simple_counts: shared_simple_counts,
            shared_simple_hoisted: shared_simple_hoisted,
            shared_simple_locals: shared_simple_locals,
            shared_simple_prefix: shared_simple_prefix
          )
          [rewritten, locals]
        end

        def rewrite_expr_with_behavior_locals(expr, counts:, hoisted:, locals:, prefix:, shared_simple_counts: nil,
                                              shared_simple_hoisted: nil, shared_simple_locals: nil, shared_simple_prefix: nil)
          return expr if expr.nil? || expr.is_a?(IR::Literal) || expr.is_a?(IR::Signal)

          shared_key = shared_simple_behavior_expr_key(expr)
          if shared_key && shared_simple_counts && shared_simple_counts[shared_key].to_i > 1
            if shared_simple_hoisted&.key?(shared_key)
              return IR::Signal.new(name: shared_simple_hoisted.fetch(shared_key), width: expr.width.to_i)
            end
          end

          oid = expr.object_id
          if hoisted.key?(oid)
            return IR::Signal.new(name: hoisted.fetch(oid), width: expr.width.to_i)
          end

          rewritten_children = expr_children(expr).map do |child|
            rewrite_expr_with_behavior_locals(
              child,
              counts: counts,
              hoisted: hoisted,
              locals: locals,
              prefix: prefix,
              shared_simple_counts: shared_simple_counts,
              shared_simple_hoisted: shared_simple_hoisted,
              shared_simple_locals: shared_simple_locals,
              shared_simple_prefix: shared_simple_prefix
            )
          end
          rewritten = rebuild_expr_with_children(expr, rewritten_children)

          if shared_key && shared_simple_counts && shared_simple_counts[shared_key].to_i > 1
            name = sanitize_name("#{shared_simple_prefix}_local_#{shared_simple_locals.length}")
            shared_simple_locals << { name: name, expr: rewritten, width: rewritten.width.to_i }
            shared_simple_hoisted[shared_key] = name
            return IR::Signal.new(name: name, width: rewritten.width.to_i)
          end

          if hoistable_behavior_expr?(expr, counts)
            name = sanitize_name("#{prefix}_local_#{locals.length}")
            locals << { name: name, expr: rewritten, width: rewritten.width.to_i }
            hoisted[oid] = name
            IR::Signal.new(name: name, width: rewritten.width.to_i)
          else
            rewritten
          end
        end

        def hoistable_behavior_expr?(expr, counts)
          counts[expr.object_id].to_i > 1 &&
            !expr.is_a?(IR::Literal) &&
            !expr.is_a?(IR::Signal)
        end

        def rebuild_expr_with_children(expr, children)
          case expr
          when IR::UnaryOp
            IR::UnaryOp.new(op: expr.op, operand: children.fetch(0), width: expr.width.to_i)
          when IR::BinaryOp
            IR::BinaryOp.new(
              op: expr.op,
              left: children.fetch(0),
              right: children.fetch(1),
              width: expr.width.to_i
            )
          when IR::Mux
            IR::Mux.new(
              condition: children.fetch(0),
              when_true: children.fetch(1),
              when_false: children.fetch(2),
              width: expr.width.to_i
            )
          when IR::Concat
            IR::Concat.new(parts: children, width: expr.width.to_i)
          when IR::Slice
            IR::Slice.new(base: children.fetch(0), range: expr.range, width: expr.width.to_i)
          when IR::Resize
            IR::Resize.new(expr: children.fetch(0), width: expr.width.to_i)
          when IR::Case
            case_values = expr.cases.keys.zip(children.drop(2)).to_h
            IR::Case.new(
              selector: children.fetch(0),
              cases: case_values,
              default: children.fetch(1),
              width: expr.width.to_i
            )
          when IR::MemoryRead
            IR::MemoryRead.new(memory: expr.memory, addr: children.fetch(0), width: expr.width.to_i)
          else
            expr
          end
        end

        def emit_structure(lines, mod, plan)
          return if mod.instances.empty?

          mod.instances.each do |inst|
            params = format_instance_params(inst.parameters || {})
            lines << "  instance :#{Raise.sanitize_name(inst.name)}, #{camelize(inst.module_name)}#{params}"
          end
          plan.fetch('routes').each do |route|
            inst = Raise.sanitize_name(route.fetch('instance'))
            port = Raise.sanitize_name(route.fetch('port'))
            endpoint = "[:#{inst}, :#{port}]"
            signal = ":#{sanitize_name(route.fetch('signal'))}"
            lines << if route.fetch('direction') == 'out'
                       "  port #{endpoint} => #{signal}"
                     else
                       "  port #{signal} => #{endpoint}"
                     end
          end
          lines << ''
        end

        def format_instance_params(parameters)
          return '' if parameters.nil? || parameters.empty?

          parts = parameters.map do |k, v|
            next unless v.is_a?(Integer) || v.is_a?(Float) || v == true || v == false
            "#{Raise.sanitize_name(k)}: #{v.inspect}"
          end.compact
          return '' if parts.empty?

          ", #{parts.join(', ')}"
        end

        def emit_sequential(lines, mod, hardware, diagnostics, strict:)
          registers = mod.regs.to_h { |reg| [sanitize_name(reg.name), reg] }
          hardware.plan.fetch('groups').each do |group|
            index = group.fetch('process')
            process = hardware.processes.fetch(index)
            targets = group.fetch('assignments')
            reset_values = group.fetch('reset_values').transform_values(&:to_i)
            lines << sequential_header_for_process(process, registers, targets.keys, reset_values: reset_values)
            assignments = targets.map do |target, id|
              { target: signal_ref(target), local_prefix: "#{sanitize_name(target)}_seq_#{index}",
                expr: hardware.exprs.fetch(id) }
            end
            emit_behavior_assignment_group(
              lines, assignments: assignments, diagnostics: diagnostics, strict: strict, indent: 4,
              shared_local_prefix: "#{sanitize_name(mod.name)}_seq_#{index}_shared"
            )
            lines << '  end'
            lines << ''
          end
        end

        def sequential_header_for_process(process, registers, target_order, reset_values:)
          header = "  sequential clock: :#{sanitize_name(process.clock || :clk)}"
          if process.reset
            reset = sanitize_name(process.reset)
            header << ", reset: :#{reset}"
            header << ", reset_kind: :sync" if process.reset_kind == :sync
            if process.reset_active_low != RHDL::DSL::Sequential.active_low_reset_name?(reset)
              header << ", reset_active_low: #{!!process.reset_active_low}"
            end
            header << ", reset_values: #{format_register_values(reset_values)}"
          end
          presets = target_order.each_with_object({}) do |target, values|
            key = sanitize_name(target)
            value = registers[key]&.initial_value
            values[key] = value unless value.nil?
          end
          header << ", initial_values: #{format_register_values(presets)}" unless presets.empty?
          "#{header} do"
        end

        def format_register_values(values)
          formatted = values.sort.map { |name, value| "#{sanitize_name(name)}: #{value.inspect}" }.join(', ')
          "{ #{formatted} }"
        end

        def emit_behavior(lines, mod, hardware, diagnostics, strict:)
          lines << '  behavior do'
          behavior_assignments = hardware.bridges.each_with_index.map do |assign, idx|
            target = sanitize_name(assign.target)
            { target: signal_ref(assign.target), expr: assign.expr, local_prefix: "#{target}_bridge_#{idx}" }
          end
          hardware.plan.fetch('assignments').each do |idx|
            assign = mod.assigns.fetch(idx)
            prefix = "#{sanitize_name(assign.target)}_expr_#{idx + hardware.bridges.length}"
            behavior_assignments << { target: signal_ref(assign.target), expr: assign.expr, local_prefix: prefix }
          end

          unless behavior_assignments.empty?
            emit_behavior_assignment_group(
              lines,
              assignments: behavior_assignments,
              diagnostics: diagnostics,
              strict: strict,
              indent: 4,
              shared_local_prefix: "#{sanitize_name(mod.name)}_behavior_shared"
            )
          end

          missing_outputs = hardware.plan.fetch('missing_outputs')
          unless missing_outputs.empty?
            if strict
              diagnostics << Diagnostic.new(
                severity: :error,
                message: "No direct output assignments were recovered for #{mod.name}; missing outputs: #{missing_outputs.to_a.sort.join(', ')}",
                line: nil,
                column: nil,
                op: 'raise.behavior'
              )
            else
              diagnostics << Diagnostic.new(
                severity: :warning,
                message: "No direct output assignments were recovered for #{mod.name}; emitted placeholders for: #{missing_outputs.to_a.sort.join(', ')}",
                line: nil,
                column: nil,
                op: 'raise.behavior'
              )

              missing_outputs.each do |name|
                lines << "    #{signal_ref(name)} <= 0"
              end
            end
          end

          lines << '  end'
        end

        def emit_behavior_assignment_group(lines, assignments:, diagnostics:, strict:, indent:, shared_local_prefix:)
          shared_simple_counts = shared_simple_expr_occurrence_counts(
            Array(assignments).map { |assignment| assignment[:expr] }
          )
          shared_simple_hoisted = {}
          shared_simple_locals = []
          rewritten_assignments = Array(assignments).map do |assignment|
            if expr_depth_exceeds?(assignment[:expr], max_depth: 2048)
              rewritten_expr = assignment[:expr]
              locals = []
            else
              rewritten_expr, locals = hoist_shared_behavior_expr(
                assignment[:expr],
                prefix: assignment[:local_prefix],
                shared_simple_counts: shared_simple_counts,
                shared_simple_hoisted: shared_simple_hoisted,
                shared_simple_locals: shared_simple_locals,
                shared_simple_prefix: shared_local_prefix
              )
            end

            {
              target: assignment[:target],
              expr: rewritten_expr,
              locals: locals
            }
          end

          Array(shared_simple_locals).each do |local|
            emit_local_binding(
              lines,
              name: local[:name],
              expr: local[:expr],
              width: local[:width],
              diagnostics: diagnostics,
              strict: strict,
              indent: indent
            )
          end

          Array(rewritten_assignments).each do |assignment|
            Array(assignment[:locals]).each do |local|
              emit_local_binding(
                lines,
                name: local[:name],
                expr: local[:expr],
                width: local[:width],
                diagnostics: diagnostics,
                strict: strict,
                indent: indent
              )
            end

            emit_assignment(
              lines,
              target: assignment[:target],
              expr: assignment[:expr],
              diagnostics: diagnostics,
              strict: strict,
              indent: indent
            )
          end
        end

        def emit_assignment(lines, target:, expr:, diagnostics:, strict:, indent:)
          cache = {}
          expr_text = expr_to_ruby_cached(expr, diagnostics, strict: strict, cache: cache)
          return if expr_text.nil? || expr_text.empty?

          prefix = ' ' * indent
          inline = "#{target} <= #{expr_text}"
          if prefix.length + inline.length <= MAX_EMITTED_LINE_LENGTH
            lines << "#{prefix}#{inline}"
            return
          end

          lines << "#{prefix}#{target} <="
          lines.concat(
            render_expr_lines(
              expr,
              diagnostics,
              strict: strict,
              indent: indent + 2,
              cache: cache
            )
          )
        end

        def emit_local_binding(lines, name:, expr:, width:, diagnostics:, strict:, indent:)
          cache = {}
          expr_text = expr_to_ruby_cached(expr, diagnostics, strict: strict, cache: cache)
          return if expr_text.nil? || expr_text.empty?

          prefix = ' ' * indent
          # References emitted as self.send(:name) already look up the DSL
          # local. An uppercase assignment would create a Ruby constant and
          # retain a proxy from the current elaboration on the component.
          binding = signal_ref(name) == name ? "#{name} = local" : 'local'
          inline = "#{binding}(:#{name}, #{expr_text}, width: #{width.to_i})"
          if prefix.length + inline.length <= MAX_EMITTED_LINE_LENGTH
            lines << "#{prefix}#{inline}"
            return
          end

          expr_lines = render_expr_lines(
            expr,
            diagnostics,
            strict: strict,
            indent: indent + 2,
            cache: cache
          )
          append_suffix_to_last_line(expr_lines, ',')

          lines << "#{prefix}#{binding}("
          lines << "#{prefix}  :#{name},"
          lines.concat(expr_lines)
          lines << "#{prefix}  width: #{width.to_i}"
          lines << "#{prefix})"
        end

        def render_expr_lines(expr, diagnostics, strict:, indent:, cache:)
          inline = expr_to_ruby_cached(expr, diagnostics, strict: strict, cache: cache)
          return [] if inline.nil? || inline.empty?

          if indent + inline.length <= MAX_EMITTED_LINE_LENGTH || !pretty_breakable_expr?(expr) || expr.is_a?(IR::Mux)
            return ["#{' ' * indent}#{inline}"]
          end

          case expr
          when IR::BinaryOp
            left_lines = render_expr_lines(expr.left, diagnostics, strict: strict, indent: indent + 2, cache: cache)
            right_lines = render_expr_lines(expr.right, diagnostics, strict: strict, indent: indent + 2, cache: cache)
            append_suffix_to_last_line(left_lines, " #{expr.op}")

            lines = ["#{' ' * indent}("]
            lines.concat(left_lines)
            lines.concat(right_lines)
            lines << "#{' ' * indent})#{binary_width_suffix(expr)}"
            lines
          when IR::Mux
            condition_lines = render_expr_lines(
              expr.condition,
              diagnostics,
              strict: strict,
              indent: indent + 2,
              cache: cache
            )
            true_lines = render_expr_lines(
              expr.when_true,
              diagnostics,
              strict: strict,
              indent: indent + 2,
              cache: cache
            )
            false_lines = render_expr_lines(
              expr.when_false,
              diagnostics,
              strict: strict,
              indent: indent + 2,
              cache: cache
            )
            append_suffix_to_last_line(condition_lines, ',')
            append_suffix_to_last_line(true_lines, ',')

            lines = ["#{' ' * indent}mux("]
            lines.concat(condition_lines)
            lines.concat(true_lines)
            lines.concat(false_lines)
            lines << "#{' ' * indent})"
            lines
          when IR::Concat
            lines = ["#{' ' * indent}cat("]
            parts = expr.parts || []
            parts.each_with_index do |part, idx|
              part_lines = render_expr_lines(part, diagnostics, strict: strict, indent: indent + 2, cache: cache)
              if idx < parts.length - 1 && !part_lines.empty?
                part_lines[-1] = "#{part_lines[-1]},"
              end
              lines.concat(part_lines)
            end
            lines << "#{' ' * indent})"
            lines
          else
            ["#{' ' * indent}#{inline}"]
          end
        end

        def expr_to_ruby_cached(expr, diagnostics, strict:, cache:)
          return nil if expr.nil?

          key = [expr.object_id, strict]
          return cache[key] if cache.key?(key)

          cache[key] = expr_to_ruby(expr, diagnostics, strict: strict, cache: cache)
        end

        def pretty_breakable_expr?(expr)
          return false if expr.is_a?(IR::BinaryOp) && (expr.signed? || comparison_op_conflicts_with_assignment?(expr.op))

          expr.is_a?(IR::BinaryOp) || expr.is_a?(IR::Mux) || expr.is_a?(IR::Concat)
        end

        def append_suffix_to_last_line(lines, suffix)
          return lines if lines.empty?

          lines[-1] = "#{lines[-1]}#{suffix}"
          lines
        end

        def comparison_op_conflicts_with_assignment?(op)
          %i[<= >=].include?(op.to_sym)
        rescue StandardError
          false
        end

        # CIRCT wraps each operation before its result is consumed. The DSL
        # widens sums and products, and simulation can retain negative
        # differences or high bits from a left shift until assignment.
        def binary_width_suffix(expr)
          return '' unless %i[+ - * <<].include?(expr.op.to_sym)

          "[#{expr.width.to_i - 1}..0]"
        end

        def expr_to_ruby(expr, diagnostics, strict: false, cache: nil)
          cache ||= {}

          case expr
          when IR::Literal
            "lit(#{expr.value.inspect}, width: #{expr.width.to_i})"
          when IR::Signal
            signal_ref(expr.name)
          when IR::BinaryOp
            left = expr_to_ruby_cached(expr.left, diagnostics, strict: strict, cache: cache)
            right = expr_to_ruby_cached(expr.right, diagnostics, strict: strict, cache: cache)
            return nil if left.nil? || right.nil?

            if expr.signed?
              method = RHDL::DSL::Signed::METHODS.key(expr.op.to_sym)
              "(#{left}).#{method}(#{right})"
            elsif comparison_op_conflicts_with_assignment?(expr.op)
              method = expr.op.to_sym == :<= ? :ule : :uge
              "(#{left}).#{method}(#{right})"
            else
              "(#{left} #{expr.op} #{right})#{binary_width_suffix(expr)}"
            end
          when IR::UnaryOp
            operand = expr_to_ruby_cached(expr.operand, diagnostics, strict: strict, cache: cache)
            return nil if operand.nil?

            case expr.op.to_s
            when 'reduce_and', 'reduce_or', 'reduce_xor' then "#{expr.op}(#{operand})"
            when '^' then "reduce_xor(#{operand})"
            else "(#{expr.op}#{operand})"
            end
          when IR::Mux
            expr_to_ruby_mux(expr, diagnostics, strict: strict, cache: cache)
          when IR::Slice
            range = expr.range
            if range.begin == range.end
              base = expr_to_ruby_cached(expr.base, diagnostics, strict: strict, cache: cache)
              return nil if base.nil?

              "#{base}[#{range.begin}]"
            else
              base = expr_to_ruby_cached(expr.base, diagnostics, strict: strict, cache: cache)
              return nil if base.nil?

              "#{base}[#{range.end}..#{range.begin}]"
            end
          when IR::Concat
            parts = expr.parts.map { |p| expr_to_ruby_cached(p, diagnostics, strict: strict, cache: cache) }
            return nil if parts.any?(&:nil?)

            "cat(#{parts.join(', ')})"
          when IR::Resize
            value = expr_to_ruby_cached(expr.expr, diagnostics, strict: strict, cache: cache)
            return nil if value.nil?

            padding = expr.width.to_i - expr.expr.width.to_i
            return "cat(lit(0, width: #{padding}), #{value})" if padding.positive?
            return "#{value}[#{expr.width.to_i - 1}..0]" if padding.negative?

            value
          when IR::Case
            selector = expr_to_ruby_cached(expr.selector, diagnostics, strict: strict, cache: cache)
            return nil if selector.nil?

            default_expr =
              if expr.default
                expr_to_ruby_cached(expr.default, diagnostics, strict: strict, cache: cache)
              else
                "lit(0, width: #{expr.width.to_i})"
              end
            return nil if default_expr.nil?

            case_entries = expr.cases.map do |keys, value|
              value_ruby = expr_to_ruby_cached(value, diagnostics, strict: strict, cache: cache)
              return nil if value_ruby.nil?

              ruby_keys = Array(keys).map { |key| ruby_case_key_literal(key) }
              key_ruby = ruby_keys.length == 1 ? ruby_keys.first : "[#{ruby_keys.join(', ')}]"
              "#{key_ruby} => #{value_ruby}"
            end

            "case_expr(#{selector}, { #{case_entries.join(', ')} }, default: #{default_expr}, width: #{expr.width.to_i})"
          when IR::MemoryRead
            addr = expr_to_ruby_cached(expr.addr, diagnostics, strict: strict, cache: cache)
            return nil if addr.nil?

            "mem_read_expr(:#{sanitize_name(expr.memory)}, #{addr}, width: #{expr.width.to_i})"
          else
            if strict
              diagnostics << Diagnostic.new(
                severity: :error,
                message: "Unsupported expression type #{expr.class}; no placeholder emission allowed",
                line: nil,
                column: nil,
                op: 'raise.expr'
              )
              nil
            else
              diagnostics << Diagnostic.new(
                severity: :warning,
                message: "Unsupported expression type #{expr.class}; using 0",
                line: nil,
                column: nil,
                op: 'raise.expr'
              )
              '0'
            end
          end
        end

        def ruby_case_key_literal(key)
          value = key.is_a?(IR::Literal) ? key.value.to_i : key.to_i
          value.inspect
        end

        def expr_to_ruby_mux(expr, diagnostics, strict:, cache:)
          chain = []
          seen = Set.new
          current = expr

          while current.is_a?(IR::Mux)
            key = current.object_id
            if seen.include?(key)
              diagnostics << Diagnostic.new(
                severity: strict ? :error : :warning,
                message: 'Detected cyclic mux chain while raising expression',
                line: nil,
                column: nil,
                op: 'raise.expr'
              )
              return nil if strict
              return '0'
            end

            seen << key
            chain << [current.condition, current.when_true]
            current = current.when_false
          end

          tail = expr_to_ruby_cached(current, diagnostics, strict: strict, cache: cache)
          return nil if tail.nil?

          rendered_pairs = []
          chain.each do |condition_expr, true_expr|
            condition = expr_to_ruby_cached(condition_expr, diagnostics, strict: strict, cache: cache)
            when_true = expr_to_ruby_cached(true_expr, diagnostics, strict: strict, cache: cache)
            return nil if condition.nil? || when_true.nil?

            rendered_pairs << [condition, when_true]
          end

          return tail if rendered_pairs.empty?

          rendered = +''
          rendered_pairs.each do |condition, when_true|
            rendered << 'mux('
            rendered << condition
            rendered << ', '
            rendered << when_true
            rendered << ', '
          end
          rendered << tail
          rendered << (')' * rendered_pairs.length)
          rendered
        end

        def format_generated_output_dir(out_dir, diagnostics)
          return unless out_dir && Dir.exist?(out_dir)

          return unless syntax_tree_available?(diagnostics)

          ruby_files = Dir.glob(File.join(out_dir, '**', '*.rb')).sort
          ruby_files.each do |path|
            format_ruby_file_with_syntax_tree(path, diagnostics)
          end
        rescue StandardError => e
          diagnostics << Diagnostic.new(
            severity: :warning,
            message: "SyntaxTree formatting failed: #{e.class}: #{e.message}",
            line: nil,
            column: nil,
            op: 'raise.format'
          )
        end

        def syntax_tree_available?(diagnostics)
          return @syntax_tree_loaded if defined?(@syntax_tree_loaded)

          begin
            require 'syntax_tree'
            @syntax_tree_loaded = true
          rescue LoadError
            diagnostics << Diagnostic.new(
              severity: :warning,
              message: 'SyntaxTree gem not available; generated files were not auto-formatted',
              line: nil,
              column: nil,
              op: 'raise.format'
            )
            @syntax_tree_loaded = false
          end
          @syntax_tree_loaded
        end

        def format_ruby_file_with_syntax_tree(path, diagnostics)
          source = File.read(path)
          formatted = if SyntaxTree.respond_to?(:format)
                        SyntaxTree.format(source)
                      else
                        SyntaxTree::Formatter.format(source)
                      end
          return if formatted == source

          File.write(path, formatted)
        rescue StandardError => e
          diagnostics << Diagnostic.new(
            severity: :warning,
            message: "SyntaxTree formatting failed for #{path}: #{e.class}: #{e.message}",
            line: nil,
            column: nil,
            op: 'raise.format'
          )
        end

        def underscore(name)
          name.to_s
              .gsub('::', '_')
              .gsub(/([A-Z]+)([A-Z][a-z])/, '\\1_\\2')
              .gsub(/([a-z\\d])([A-Z])/, '\\1_\\2')
              .tr('.', '_')
              .downcase
              .gsub(/[^a-z0-9_]/, '_')
        end

        def camelize(name)
          tokens = underscore(name).split('_').reject(&:empty?)
          camel = tokens.map(&:capitalize).join
          camel = 'RaisedModule' if camel.empty?
          camel = "M#{camel}" if camel.match?(/\A\d/)
          camel
        end

        def sanitize_name(name)
          value = name.to_s.gsub(/[^A-Za-z0-9_]/, '_')
          value = "_#{value}" if value.empty? || value.match?(/\A\d/)
          value = "_#{value}" if ruby_reserved_word?(value)
          value
        end

        def signal_ref(name)
          ident = sanitize_name(name)
          return ident if ident.match?(/\A[a-z_][a-z0-9_]*\z/)

          "self.send(:#{ident})"
        end

        def ruby_reserved_word?(value)
          reserved = %w[
            BEGIN END alias and begin break case class def defined? do else elsif end ensure false for if in module
            next nil not or redo rescue retry return self super then true undef unless until when while yield
            __FILE__ __LINE__ __ENCODING__
          ]
          reserved.include?(value) || numbered_parameter_identifier?(value)
        end

        def numbered_parameter_identifier?(value)
          value.to_s.match?(/\A_[1-9]\d*\z/)
        end
      end
    end
  end
end
