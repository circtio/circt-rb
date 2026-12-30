# frozen_string_literal: true

require_relative 'expressions'
require_relative 'memory'

module RHDL
  module Codegen
    module CIRCT
      module Source
        module FIRRTL
          # All resolution uses host SSA identities. Only the final Ruby
          # declarations and references are named. This also handles repeated
          # subfield operations referring to the same sink.
          class Component
            include Expressions
            include Memory

            KEYWORDS = %w[alias and begin break case class def defined do else elsif end ensure false for if in
                          module next nil not or redo rescue retry return self super then true undef unless until
                          when while yield it __LINE__ __FILE__ __ENCODING__].freeze
            # BehaviorEvaluator installs a method for every pin and wire. A
            # collision can suppress the block that defines the hardware.
            HELPERS = %w[cat mux lit reduce_and reduce_or reduce_xor mem_read_expr evaluate instance_eval
                         define_singleton_method singleton_method_added method_missing send __send__].freeze

            attr_reader :metadata

            def initialize(name, op, classes, path)
              @name, @op, @classes = name, op, classes
              @filename = path.to_s.tr('\\', '/').split('/').last || 'input.fir'
              @metadata = {
                'source' => source_file(op[:origins].first&.dig(:file)),
                'configuration' => 'fixed', 'parameters' => {}, 'locations' => {},
                'uninitialized' => [], 'instances' => {}, 'memories' => {}
              }
              @ports, @instances, @storage = [], [], []
              @bundle_classes = {}
              @values, @wires, @symbols = {}, {}, {}
              @registers, @memories, @memory_fields = {}, [], {}
              @drivers, @definitions, @required = {}, {}, []
              @next_names = Hash.new(0)
              @uses = Host.source_operations(op).flat_map { |item| item[:operands] }.tally
            end

            def generate
              block = @op[:regions].first[:blocks].fetch(0)
              @op.fetch(:ports).zip(block[:arguments]).each { |port, arg| declare_port(port, arg) }
              visit(block[:operations])
              finish_memories
              (@required - @drivers.keys).each { |key| raise ArgumentError, "Undriven FIRRTL port #{@name}.#{key}" }

              base = @registers.empty? ? 'Component' : 'SequentialComponent'
              lines = ['# frozen_string_literal: true', '', "# Elaborated FIRRTL (fixed configuration): #{location(@op)}",
                       "class #{@classes.fetch(@name)} < RHDL::Sim::#{base}",
                       "  def self.verilog_module_name = #{@name.inspect}", '']
              lines << '  include RHDL::DSL::Sequential' unless @registers.empty?
              lines << '  include RHDL::DSL::Memory' unless @memories.empty?
              lines.concat(@ports)
              lines << ''
              @wires.each { |name, width| lines << "  wire :#{name}#{width_arg(width)}" }
              lines.concat(@storage).concat(@instances)
              emit_sequential(lines)
              combinational = @definitions.merge(@drivers.except(*@registers.keys, *@memory_fields.keys))
              unless combinational.empty?
                lines << '' << '  behavior do'
                combinational.each { |key, value| lines << assignment(key, value) }
                lines << '  end'
              end
              lines << 'end'
              lines.join("\n") + "\n"
            end

            private

            # A Chisel build can annotate every operation with absolute local
            # paths. Retain the project-relative Scala location where possible.
            def source_file(file)
              file = @filename if file.to_s.empty? || file == '<stdin>'
              path = file.tr('\\', '/').gsub(/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/, '?')
              parts = path.split('/').reject { |part| part.empty? || part == '.' }
              if path.start_with?('/') || path.match?(/\A[\w+.-]+:/) || parts.include?('..')
                parts = parts.drop(parts.rindex('..') + 1) if parts.include?('..')
                parts = parts.include?('src') ? parts.drop(parts.index('src')) : parts.last(1)
              end
              parts.empty? ? 'input.fir' : parts.join('/')
            end

            def location(op)
              origin = op[:origins].first
              return @metadata.fetch('source').dump unless origin

              file = source_file(origin[:file]).dump[1...-1]
              "#{file}:#{origin[:line]}:#{origin[:column]}"
            end

            def remember(key, op)
              @metadata['locations'][key] = op[:origins].map do |origin|
                origin.transform_keys(&:to_s).merge('file' => source_file(origin[:file]))
              end
            end

            def width_arg(width)
              width == 1 ? '' : ", width: #{width}"
            end

            def identifier(raw)
              name = raw.to_s
              unless name.match?(/\A[a-zA-Z_][a-zA-Z0-9_]*\z/) && !HELPERS.include?(name)
                raise ArgumentError, "Unsupported FIRRTL identifier #{name.inspect} in #{@name}"
              end

              name
            end

            def reference(name)
              if KEYWORDS.include?(name) || name.match?(/\A(?:[A-Z]|_[1-9]\d*\z)/)
                "self.send(:#{name})"
              else
                name
              end
            end

            def signal(type, raw, wire: true)
              key = identifier(raw)
              case type[:kind]
              when :bundle
                members = type.fetch(:fields).map { |f| signal(f[:type_info], "#{key}_#{f[:name]}", wire: wire) }
              when :vector
                members = type.fetch(:count).times.map { |i| signal(type[:element], "#{key}_#{i}", wire: wire) }
              when :uint, :sint, :clock, :async_reset
                raise ArgumentError, "Unsupported FIRRTL width for #{key}" unless type[:width]&.positive?
                raise ArgumentError, "Duplicate FIRRTL identifier #{@name}.#{key}" if @symbols.key?(key)

                @wires[key] = type[:width] if wire
              else
                raise ArgumentError, "Unsupported FIRRTL type #{type[:type]} for #{key}"
              end
              result = Value.new(name: key, code: reference(key), type: type, children: members)
              @symbols[key] = result unless members
              result
            end

            def each_leaf(value, flipped = false, &block)
              return yield(value, flipped) unless value.aggregate?

              value.children.each_with_index do |child, index|
                flip = value.type.dig(:fields, index, :flip)
                each_leaf(child, flip ? !flipped : flipped, &block)
              end
            end

            def declare_port(port, arg)
              name, type = port.values_at(:name, :type_info)
              value = @values[arg[:id]] = signal(type, name, wire: false)
              output = port[:direction] == 'out'
              direction = output ? 'output' : 'input'
              leaves = []
              each_leaf(value) do |leaf, flip|
                out = output != flip
                @required << leaf.name if out
                leaves << [leaf, out]
              end
              if type[:kind] == :vector && !type[:element][:fields] && !type[:element][:element]
                @ports << "  #{direction}_vec :#{name}, count: #{type[:count]}#{width_arg(type[:element][:width])}"
              elsif value.aggregate?
                # The current Bundle DSL has one level of fields. Keep the
                # original field path in each member and its effective flip.
                klass = "#{FIRRTL.class_name(name)}Fields"
                if @bundle_classes.key?(klass) || @classes.value?(klass)
                  raise ArgumentError, "Ambiguous bundle class #{klass} in #{@name}"
                end

                @bundle_classes[klass] = true
                @ports << "  class #{klass} < RHDL::Sim::Bundle"
                leaves.each do |leaf, out|
                  field = leaf.name.delete_prefix("#{name}_")
                  @ports << "    field #{field.to_sym.inspect}#{width_arg(leaf.width)}, direction: :#{out ? 'output' : 'input'}"
                end
                @ports << '  end'
                @ports << "  #{direction}_bundle :#{name}, #{klass}, flipped: false"
              else
                @ports << "  #{direction} :#{name}#{width_arg(value.width)}"
              end
            end

            def visit(operations)
              operations.each do |op|
                kind = op[:name].delete_prefix('firrtl.')
                args = op[:operands].map { |id| @values.fetch(id) }
                attrs = op[:attributes]
                result = op[:results].first
                type = result&.fetch(:type_info)
                value = case kind
                        when 'when' then conditional(op, args.first)
                        when 'matchingconnect', 'connect' then connect(*args)
                        when 'subfield' then args.first.children.fetch(attrs.fetch('fieldIndex'))
                        when 'subindex' then args.first.children.fetch(attrs.fetch('index'))
                        when 'instance' then instance(op)
                        when 'mem' then memory(op)
                        when 'node' then node(op, args.first)
                        when 'wire', 'reg', 'regreset' then declaration(op, args, kind)
                        else operation(kind, attrs, args, type)
                        end
                @values[result[:id]] = value if result && value.is_a?(Value)
              rescue ArgumentError, KeyError, IndexError => e
                raise ArgumentError, "#{@name} #{op[:name]} at #{location(op)}: #{e.message}"
              end
            end

            def node(op, source)
              result = op[:results].first
              name = op[:attributes].fetch('name')
              # Chisel invents many single-use temporaries for subexpressions.
              # Inline only short ones. Preserve the user's named bindings.
              if name.start_with?('_') && @uses[result[:id]] == 1 && !source.aggregate? && source.expr.length < 92
                return source
              end

              target = signal(result[:type_info], name)
              remember(name, op)
              assign_leaves(target, source) { |leaf, rhs| @definitions[leaf.name] = fit(rhs, leaf.type) }
              target
            end

            def declaration(op, args, kind)
              target = signal(op[:results].first[:type_info], op[:attributes].fetch('name'))
              remember(target.name, op)
              return target if kind == 'wire'

              clock, reset, init = args
              raise ArgumentError, 'Register needs a named clock' unless clock.name

              assign_leaves(target, init) do |leaf, rhs|
                @registers[leaf.name] = [clock, reset, rhs && fit(rhs, leaf.type)]
                @metadata['uninitialized'] << leaf.name unless rhs
                @drivers[leaf.name] = leaf # the absent path holds the previous value
              end
              target
            end

            def instance(op)
              attrs = op[:attributes]
              name = identifier(attrs.fetch('name'))
              component = attrs.fetch('moduleName')
              remember(name, op)
              @metadata['instances'][name] = component
              @instances << '' << "  instance :#{name}, #{@classes.fetch(component)}"
              op[:results].each_with_index do |result, i|
                prefix = "#{name}_"
                port = attrs.fetch('portNames').fetch(i)
                value = signal(result[:type_info], "#{prefix}#{port}")
                @values[result[:id]] = value
                output = attrs.fetch('portDirections').fetch(i) == 1
                each_leaf(value) do |leaf, flip|
                  pin = "[:#{name}, :#{leaf.name.delete_prefix(prefix)}]"
                  if output != flip
                    @instances << "  port #{pin} => :#{leaf.name}"
                  else
                    @instances << "  port :#{leaf.name} => #{pin}"
                    @required << leaf.name
                  end
                end
              end
              nil
            end

            def assign_leaves(target, source, &block)
              return yield(target, source) unless target.aggregate?

              target.children.each_with_index do |child, index|
                from = source&.children&.fetch(index)
                if from && target.type.dig(:fields, index, :flip)
                  assign_leaves(from, child, &block)
                else
                  assign_leaves(child, from, &block)
                end
              end
            end

            def connect(target, source)
              assign_leaves(target, source) do |leaf, rhs|
                raise ArgumentError, 'Dynamic FIRRTL write target is unsupported' unless leaf.name

                @drivers[leaf.name] = rhs.code ? fit(rhs, leaf.type) : rhs
              end
            end

            def conditional(op, predicate)
              # Both arms see the same earlier connects. Merge the final
              # drivers so later statements still override earlier branches.
              previous = @drivers
              yes, no = op[:regions].map do |region|
                @drivers = previous.dup
                region[:blocks].each { |block| visit(block[:operations]) }
                @drivers
              end
              @drivers = previous
              (yes.keys | no.keys).each do |key|
                a, b = yes[key], no[key]
                next if a.equal?(b)

                @drivers[key] = if @memory_fields.key?(key) && (!a&.code || !b&.code)
                                  # CHIRRTL emits invalid defaults for disabled
                                  # ports. Only their enable is observable.
                                  a&.code ? a : b
                                elsif a&.code && b&.code
                                  next_value(key, predicate, a, b, op)
                                else
                                  Value.new(type: @symbols.fetch(key).type)
                                end
              end
            end

            # Bound lines and avoid copying a long earlier driver into every
            # branch of a priority cascade. Keep the temporary linked to the
            # original when statement in the source map.
            def next_value(key, predicate, a, b, op)
              value = select(predicate, a, b, @symbols.fetch(key).type)
              return value if value.expr.size < 90 || @memory_fields.key?(key)

              @next_names[key] += 1
              wire = signal(value.type, "#{key}_next_#{@next_names[key]}")
              remember(wire.name, op)
              @definitions[wire.name] = value
              wire
            end

            def assignment(key, value)
              "    #{reference(key)} <= #{value.expr}"
            end

            def emit_sequential(lines)
              groups = Hash.new { |h, k| h[k] = [] }
              @registers.each do |key, (clock, reset, init)|
                initial = init&.number
                if reset && (!reset.name || initial.nil?)
                  raise ArgumentError, 'Dynamic asynchronous reset value' if reset.type[:kind] == :async_reset

                  @drivers[key] = select(reset, init, @drivers.fetch(key), @symbols.fetch(key).type)
                  reset = nil
                end
                kind = reset&.type&.fetch(:kind) == :async_reset ? :async : :sync
                groups[[clock.name, reset&.name, kind]] << [key, initial]
              end

              groups.each do |(clock, reset, kind), registers|
                header = +"  sequential clock: :#{clock}"
                if reset
                  header << ", reset: :#{reset}, reset_kind: :#{kind}, reset_active_low: false"
                  entries = registers.map { |key, n| "#{key}: #{n}" }
                  header << ",\n             reset_values: { "
                  header << entries.each_slice(4).map { |group| group.join(', ') }.join(",\n                             ")
                  header << ' }'
                end
                lines << '' << "#{header} do"
                registers.each { |key, _| lines << assignment(key, @drivers.fetch(key)) }
                lines << '  end'
              end
            end
          end
        end
      end
    end
  end
end
