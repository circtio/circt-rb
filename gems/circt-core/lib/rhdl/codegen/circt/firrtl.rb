# frozen_string_literal: true

require 'digest/sha2'
require 'json'
require 'set'
require 'rhdl/workspace'
require_relative 'ir'
require_relative 'drivers'
require_relative 'firrtl/expressions'
require_relative 'firrtl/packed_wiring'
require_relative 'firrtl/ports'
require_relative 'firrtl/memories'
require_relative 'firrtl/state'
require_relative 'firrtl/attributes'
require_relative 'firrtl/lowering'

module RHDL
  module Codegen
    module CIRCT
      # Serialize elaborated modules directly, before any lowering or
      # optimization. Each child definition already has fixed parameters.
      module FIRRTL
        IR = RHDL::Codegen::CIRCT::IR
        VERSION = '5.1.0'
        module_function

        # Read the entry point only after firtool has validated the input.
        # HW may have several public roots and drops the circuit declaration.
        def circuit_name(source)
          source.each_line do |line|
            header = line.match(/\A\s*circuit\s+(?:`([^`]+)`|([A-Za-z_][A-Za-z0-9_$]*))\s*:/)
            return header[1] || header[2] if header
          end
          nil
        end

        def generate(mod)
          generate_hierarchy([mod], top_name: mod.name)
        end

        def generate_hierarchy(modules, top_name:, sources: nil, roots: {}, latches: [])
          check_names!(modules, 'module')
          lookup = modules.to_h { |mod| [mod.name.to_s, mod] }
          raise ArgumentError, "Unknown FIRRTL top #{top_name}" unless lookup.key?(top_name.to_s)

          annotations = []
          top = sanitize(top_name)
          bodies = modules.map do |mod|
            Emitter.new(mod, lookup, top, annotations, sources, roots[mod.name.to_s]).emit(latches)
          end
          header = "FIRRTL version #{VERSION}\ncircuit #{top}:"
          header << "%[#{JSON.generate(annotations)}]" unless annotations.empty?
          "#{header}\n#{bodies.join("\n\n")}\n"
        end

        def sanitize(raw)
          id = raw.to_s.gsub(/[^a-zA-Z0-9_$]/, '_')
          raise ArgumentError, 'Empty FIRRTL identifier' if id.empty?

          id.match?(/\A[0-9$]/) ? "_#{id}" : id
        end

        # Unlike private temporary names, ports and modules form an ABI.
        # A suffix would leave the parent referring to the wrong child port.
        def check_names!(items, kind)
          seen = {}
          items.each do |item|
            raw = item.name.to_s
            key = sanitize(raw)
            if seen.key?(key)
              raise ArgumentError, "Conflicting FIRRTL #{kind} names #{seen[key]} and #{raw}"
            end
            seen[key] = raw
          end
          seen.each do |key, raw|
            raise ArgumentError, "Invalid FIRRTL #{kind} name #{raw.inspect}" unless key == raw
          end
        end

        class Emitter
          include Drivers
          include Expressions
          include Ports
          include Memories
          include State
          include Attributes

          def initialize(mod, lookup, top, annotations, sources, root)
            @mod = mod
            @lookup = lookup
            @module_name = FIRRTL.sanitize(mod.name)
            @top_name = top
            @annotations = annotations
            @sources = sources
            @source_prefixes = RHDL::Workspace.source_prefixes(root)
            @lines = []
            @names = {}
            @reserved = Set.new
            @suffixes = Hash.new(1)
            @ports = {}
            @widths = {}
            @drivers = {}
            @origins = {}
            @instances = {}
          end

          def emit(latches)
            # Keep specialized children visible, even with constant or unused
            # inputs. Debug and simulation APIs expose the complete hierarchy.
            @lines << "  public module #{@module_name}:"
            declare_ports
            annotate_parameters
            prepare_drivers
            @processes = @mod.processes + @mod.sync_read_ports.map { |port| clocked_memory_read(port) }
            prepare_state
            prepare_assignments(latches)
            PackedWiring.resolve!(@assigns, @widths, instances: @mod.instances, modules: @lookup)
            prepare_expressions
            prepare_memories

            # FIRRTL requires declarations before use. The graph may include
            # forward references between instances and next-state expressions.
            declare_wires
            declare_instances
            emit_state_declarations
            emit_memories
            emit_connections
            emit_assignments
            emit_state_updates
            emit_memory_writes
            @lines << '    skip' if @lines.length == 1
            @lines.join("\n")
          end

          private

          def prepare_drivers
            (@mod.nets + @mod.regs).each { |net| @widths[net.name.to_s] ||= net.width }
            @mod.assigns.each do |assignment|
              target = assignment.target.to_s
              @widths[target] ||= assignment.expr.width
              @origins[target] = assignment.origin if assignment.origin
            end
            @mod.instances.each do |instance|
              child = @lookup.fetch(instance.module_name.to_s) do
                raise ArgumentError, "Missing definition #{instance.module_name} in #{@mod.name}"
              end
              ports = child.ports.to_h { |port| [port.name.to_s, port] }
              instance.connections.each do |conn|
                next if conn.signal.nil?
                port = ports.fetch(conn.port_name.to_s)
                next unless port.direction.to_s == 'out'

                target = conn.signal.to_s
                # The child port already provides the hierarchical probe.
                # A second, preserved wire would shadow that exact path.
                if target == "#{instance.name}__#{port.name}" && !@ports.key?(target)
                  @names[target] ||= fresh("_#{target}")
                end
                @drivers[target] = :instance
                @widths[target] ||= port.width
              end
            end
          end

          def prepare_assignments(latches)
            state_targets.each do |target, bits|
              @drivers[target] = :state
              @widths[target] ||= bits
            end
            @assigns = {}
            @mod.assigns.group_by { |a| a.target.to_s }.each do |key, assignments|
              next if @drivers.key?(key)

              values = assignments.map(&:expr)
              value = values.one? ? values.first : preferred_assigned_expr(key, values)
              @assigns[key] = value
              # A truncation on the driver does not change whether it holds.
              value = value.expr while value.is_a?(IR::Resize)
              gate = value.is_a?(IR::BinaryOp) && value.width == 1 && %i[& |].include?(value.op.to_sym)
              if (value.is_a?(IR::Mux) || gate) && IR.references_signal?(value, key)
                latches << "#{@module_name}.#{key}".freeze
              end
            end
          end

          def declare_wires
            @widths.each do |raw, bits|
              next if @ports.key?(raw) || @drivers[raw] == :state

              @lines << "    wire #{name(raw)}: UInt<#{bits}>#{loc(@origins[raw])}"
            end
            state_targets.each_key do |raw|
              @names[raw] = fresh("#{raw}_q") if @ports.key?(raw)
              name(raw)
            end
          end

          def declare_instances
            @mod.instances.each do |instance|
              id = @instances[instance] = fresh(instance.name)
              @lines << "    inst #{id} of #{FIRRTL.sanitize(instance.module_name)}"
            end
          end

          def emit_connections
            @instances.each do |instance, id|
              bindings = instance.connections.to_h { |conn| [conn.port_name.to_s, conn.signal] }
              @lookup.fetch(instance.module_name.to_s).ports.each do |port|
                ref = "#{id}.#{port_reference(port)}"
                value = bindings[port.name.to_s]
                if port.direction.to_s == 'out'
                  next if value.nil?

                  @lines << "    connect #{name(value)}, #{resize(ref, port.width, width(value))}"
                else
                  rhs = case value
                        when nil then literal(port.default || 0, port.width)
                        when IR::Expr then resized(value, port.width)
                        else signal(value, port.width)
                        end
                  @lines << "    connect #{ref}, #{rhs}"
                end
              end
            end
          end

          def emit_assignments
            @widths.each do |raw, bits|
              if @drivers[raw] == :state && @ports.key?(raw)
                @lines << "    connect #{@ports.fetch(raw)}, #{name(raw)}"
              end
              next if @drivers.key?(raw)

              # Like the interpreter, declared but undriven storage starts
              # at zero. References to undeclared signals are errors.
              value = @assigns[raw]
              rhs = value ? resized(value, bits) : literal(0, bits)
              @lines << "    connect #{name(raw)}, #{rhs}#{loc(@origins[raw])}"
            end
          end

          def width(raw)
            @widths.fetch(raw.to_s) do
              raise ArgumentError, "Unresolved signal #{raw.inspect} in #{@mod.name}"
            end
          end
          alias find_width width

          def signal(raw, bits)
            resize(name(raw), width(raw), bits)
          end

          def name(raw)
            @names[raw.to_s] ||= fresh(raw)
          end

          def fresh(hint)
            base = FIRRTL.sanitize(hint)
            id = base
            until @reserved.add?(id)
              @suffixes[base] += 1
              id = "#{base}_#{@suffixes[base]}"
            end
            id
          end

          def loc(origin)
            path, line = origin
            return '' if path.to_s.empty? || line.to_i < 1

            # Use portable source labels. Never inspect a path received from
            # an input MLIR or FIRRTL file.
            prefix = @source_prefixes.find { |dir| path.start_with?(dir) }
            file = prefix ? path.delete_prefix(prefix) : File.basename(path)
            return '' if file.match?(/[[:cntrl:]\[\]\\]/)

            if @sources && !@sources.key?(file) && File.file?(path)
              @sources[file] = Digest::SHA256.file(path).hexdigest
            end
            " @[#{file} #{line}:1]"
          end
        end
      end
    end
  end
end
