# frozen_string_literal: true

module RHDL
  module Codegen
    module CIRCT
      module Source
        module FIRRTL
          # Format an already resolved native plan. All clock groups, drivers,
          # memory modes, bit widths and sign extensions are explicit.
          class Component
            KEYWORDS = %w[alias and begin break case class def defined do else elsif end ensure false for if in
                          module next nil not or redo rescue retry return self super then true undef unless until
                          when while yield it __LINE__ __FILE__ __ENCODING__].freeze
            HELPERS = %w[cat mux lit reduce_and reduce_or reduce_xor mem_read_expr evaluate instance_eval
                         define_singleton_method singleton_method_added method_missing send __send__].freeze
            BINARY = { 'add' => '+', 'sub' => '-', 'mul' => '*', 'div' => '/', 'mod' => '%',
                       'and' => '&', 'or' => '|', 'xor' => '^', 'lt' => '<', 'gt' => '>',
                       'eq' => '==', 'neq' => '!=', 'shl' => '<<', 'shr' => '>>' }.freeze
            METHODS = %w[slt sgt sle sge ule uge divs mods shrs].freeze
            REDUCTIONS = { 'andr' => 'and', 'orr' => 'or', 'xorr' => 'xor' }.freeze

            def initialize(name, plan, classes, source)
              @name, @plan, @classes, @source = name, plan, classes, source
              @nodes = plan.fetch('expressions')
              @code = {}
              @bundle_classes = {}
            end

            def generate
              sequential = @plan.fetch('sequential')
              base = sequential.empty? ? 'Component' : 'SequentialComponent'
              lines = ['# frozen_string_literal: true', '', "# Elaborated FIRRTL (fixed configuration): #{location}",
                       "class #{@classes.fetch(@name)} < RHDL::Sim::#{base}",
                       "  def self.verilog_module_name = #{@name.inspect}", '']
              lines << '  include RHDL::DSL::Sequential' unless sequential.empty?
              lines << '  include RHDL::DSL::Memory' unless @plan.fetch('storage').empty?
              @plan.fetch('ports').each { |port| declare_port(lines, port) }
              lines << ''
              @plan.fetch('wires').each { |key, width| lines << "  wire :#{identifier(key)}#{width_arg(width)}" }
              @plan.fetch('storage').each { |item| lines << memory(item) }
              @plan.fetch('instances').each { |inst| instance(lines, inst) }
              sequential.each { |group| emit_sequential(lines, group) }
              combinational = @plan.fetch('combinational')
              unless combinational.empty?
                lines << '' << '  behavior do'
                combinational.each { |key, id| lines << assignment(key, id) }
                lines << '  end'
              end
              lines << 'end'
              lines.join("\n") + "\n"
            end

            private

            def location
              origin = @plan.fetch('origins').first
              return @source.dump unless origin

              "#{origin.fetch('file').dump[1...-1]}:#{origin.fetch('line')}:#{origin.fetch('column')}"
            end

            def width_arg(width)
              width == 1 ? '' : ", width: #{width}"
            end

            def identifier(name)
              unless name.match?(/\A[a-zA-Z_][a-zA-Z0-9_]*\z/) && !HELPERS.include?(name)
                raise ArgumentError, "Unsupported FIRRTL identifier #{name.inspect} in #{@name}"
              end

              name
            end

            def reference(name)
              name = identifier(name)
              if KEYWORDS.include?(name) || name.match?(/\A(?:[A-Z]|_[1-9]\d*\z)/)
                "self.send(:#{name})"
              else
                name
              end
            end

            def declare_port(lines, port)
              name = identifier(port.fetch('name'))
              direction = port.fetch('output') ? 'output' : 'input'
              if port.key?('count')
                lines << "  #{direction}_vec :#{name}, count: #{port.fetch('count')}#{width_arg(port.fetch('width'))}"
              elsif port.key?('members')
                klass = "#{FIRRTL.class_name(name)}Fields"
                if @bundle_classes.key?(klass) || @classes.value?(klass)
                  raise ArgumentError, "Ambiguous bundle class #{klass} in #{@name}"
                end

                @bundle_classes[klass] = true
                lines << "  class #{klass} < RHDL::Sim::Bundle"
                port.fetch('members').each do |key, width, out|
                  field = identifier(key).delete_prefix("#{name}_")
                  lines << "    field #{field.to_sym.inspect}#{width_arg(width)}, direction: :#{out ? 'output' : 'input'}"
                end
                lines << '  end'
                lines << "  #{direction}_bundle :#{name}, #{klass}, flipped: false"
              else
                lines << "  #{direction} :#{name}#{width_arg(port.fetch('width'))}"
              end
            end

            def memory(item)
              name = identifier(item.fetch('name'))
              case item.fetch('kind')
              when 'memory'
                "  memory :#{name}, depth: #{item.fetch('depth')}, width: #{item.fetch('width')}"
              when 'sync_write', 'sync_read'
                data, clock, enable, addr = %w[data clock enable addr].map { |key| identifier(item.fetch(key)) }
                pins = "clock: :#{clock}, enable: :#{enable}, addr: :#{addr}"
                if item.fetch('kind') == 'sync_write'
                  "  sync_write :#{name}, #{pins}, data: :#{data}"
                else
                  "  sync_read :#{data}, from: :#{name}, #{pins}"
                end
              else raise ArgumentError, 'Unsupported memory declaration'
              end
            end

            def instance(lines, inst)
              name = identifier(inst.fetch('name'))
              lines << '' << "  instance :#{name}, #{@classes.fetch(inst.fetch('module'))}"
              inst.fetch('connections').each do |port, key, output|
                pin = "[:#{name}, :#{identifier(port)}]"
                wire = ":#{identifier(key)}"
                lines << (output ? "  port #{pin} => #{wire}" : "  port #{wire} => #{pin}")
              end
            end

            def emit_sequential(lines, group)
              header = +"  sequential clock: :#{identifier(group.fetch('clock'))}"
              registers = group.fetch('registers')
              if (reset = group.fetch('reset'))
                header << ", reset: :#{identifier(reset)}, reset_kind: :#{group.fetch('reset_kind')}, reset_active_low: false"
                entries = registers.map { |key, n, _| "#{identifier(key)}: #{n}" }
                header << ",\n             reset_values: { "
                header << entries.each_slice(4).map { |slice| slice.join(', ') }.join(",\n                             ")
                header << ' }'
              end
              lines << '' << "#{header} do"
              registers.each { |key, _, id| lines << assignment(key, id) }
              lines << '  end'
            end

            def assignment(key, id)
              "    #{reference(key)} <= #{expr(id)}"
            end

            def expr(id)
              @code[id] ||= format_node(*@nodes.fetch(id).first)
            end

            def format_node(kind, args)
              a, b, c = args
              case kind
              when 'signal' then reference(args)
              when 'literal' then "lit(#{a}, width: #{b})"
              when 'slice' then b == c ? "#{expr(a)}[#{b}]" : "#{expr(a)}[#{b}..#{c}]"
              when 'repeat' then "#{expr(a)}.replicate(#{b})"
              when 'memory_read' then "mem_read_expr(:#{identifier(a)}, #{expr(b)}, width: #{c})"
              when 'unary' then a == 'not' ? "(~#{expr(b)})" : "reduce_#{REDUCTIONS.fetch(a)}(#{expr(b)})"
              when 'mux' then "mux(#{expr(a)}, #{expr(b)}, #{expr(c)})"
              when 'binary'
                return "cat(#{expr(b)}, #{expr(c)})" if a == 'cat'
                return "#{expr(b)}.#{a}(#{expr(c)})" if METHODS.include?(a)

                "(#{expr(b)} #{BINARY.fetch(a)} #{expr(c)})"
              else raise ArgumentError, "Unsupported expression #{kind.inspect}"
              end
            end
          end
        end
      end
    end
  end
end
