# frozen_string_literal: true

require 'set'
require_relative '../raise'

module RHDL
  module Codegen
    module CIRCT
      module Raise
        # The source tree owns its logic. Neither the Slang graph nor the
        # original Moore assembly is serialized into the generated classes.
        class Verilog
          HELPERS = %w[lit param cat mux reduce_and reduce_or reduce_xor local
                       case_expr mem_read_expr evaluate instance_eval send
                       method_missing define_singleton_method singleton_method_added __send__ object_id it].freeze

          def self.emit(modules)
            # Preserve Moore's class per specialization, but keep one editable
            # implementation per generator. Only share when all declarations
            # and logic render identically after removing parameter defaults.
            reusable = modules.values.select { |mod| mod['configuration'] == 'reusable' }
            groups = reusable.group_by do |mod|
              normalized = mod.merge('name' => mod.fetch('definition'),
                                     'parameters' => mod.fetch('parameters').transform_values { 1 })
              new(normalized).emit
            end
            templates = {}
            groups.each_value do |family|
              next if family.one?

              template = family.min_by { |mod| [mod['name'].length, mod['name']] }.fetch('name')
              family.each { |mod| templates[mod.fetch('name')] = template }
            end
            modules.transform_values { |mod| new(mod).emit(templates[mod.fetch('name')]) }
          end

          def initialize(mod)
            @mod = mod
            @nodes = mod.fetch('nodes')
            @lines = []
            @names = {}
            @temporary = 0
            validate_names!
          end

          def ident(value)
            @names[value] ||= begin
              name = Raise.sanitize_name(value)
              HELPERS.include?(name) ? "sv_#{name}" : name
            end
          end

          def ref(value)
            name = ident(value)
            name.match?(/\A[A-Z]/) ? "self.#{name}" : name
          end

          def emit(template = nil)
            sequential = @mod.fetch('sequential').any?
            base = sequential ? 'SequentialComponent' : 'Component'
            name = @mod.fetch('name')
            pos = @mod.fetch('position')
            source = pos.fetch('source').dump[1...-1]
            @lines << '# frozen_string_literal: true' << ''
            notice = @mod.fetch('notice', '')
            unless notice.empty?
              notice.each_line(chomp: true) { |line| @lines << "# #{line}".rstrip }
              @lines << ''
            end
            @lines << "# #{source}:#{pos.fetch('line')} (#{@mod.fetch('configuration')} configuration)"
            if template && name != template
              @lines << "class #{Raise.camelize(name)} < #{Raise.camelize(template)}"
              identity(name)
              @lines << '' << '  define_logic'
              return (@lines << 'end' << '').join("\n")
            end
            @lines << "class #{Raise.camelize(name)} < RHDL::Sim::#{base}"
            @lines << '  include RHDL::DSL::Behavior'
            @lines << '  include RHDL::DSL::Sequential' if sequential
            @lines << '  include RHDL::DSL::Memory' if @mod.fetch('memories').any?
            identity(name)
            declarations
            instances
            start = @lines.size
            @mod.fetch('sequential').each { |seq| clocked(seq) }
            assignments('behavior', @mod.fetch('behavior')) unless @mod.fetch('behavior').empty?
            if template
              body = @lines.slice!(start..)
              @lines << '' << '  def self.define_logic'
              body.drop(1).each { |line| @lines << line.gsub(/^(.+)/, '  \\1') }
              @lines << '  end' << '' << '  define_logic'
            end
            (@lines << 'end' << '').join("\n")
          end

          private

          def validate_names!
            names = @mod.fetch('ports').map { |_, name, *| name } + @mod.fetch('wires').keys +
                    @mod.fetch('memories').keys + @mod.fetch('parameters').keys + @mod.fetch('instances').map(&:first)
            names.group_by { |name| ident(name) }.each do |ruby, group|
              next if group.one?

              pos = @mod.fetch('position')
              raise Source::Error, "#{pos.fetch('source')}:#{pos.fetch('line')}:#{pos.fetch('column')}: " \
                                   "#{group.join(', ')} map to the same Ruby name #{ruby}"
            end
            @declared = names.map { |name| ident(name) }.to_set
          end

          def identity(name)
            @lines << '' << '  def self.verilog_module_name' << "    #{name.dump}" << '  end'
            @lines << '' if @mod.fetch('parameters').any?
            @mod.fetch('parameters').each do |name, value|
              @lines << "  parameter :#{ident(name)}, default: #{value}"
            end
          end

          def declarations
            if @mod.fetch('constants', {}).any?
              @lines << ''
              @mod.fetch('constants').each { |key, value| @lines << "  #{key} = #{number(value)}" }
            end
            @lines << ''
            @mod.fetch('ports').each do |direction, name, width, _signed|
              declare(direction == 'in' ? 'input' : 'output', name, width)
            end
            @lines << '' if @mod.fetch('wires').any?
            @mod.fetch('wires').each { |name, width| declare('wire', name, width) }
            @lines << '' if @mod.fetch('memories').any?
            @mod.fetch('memories').each do |name, (depth, width)|
              initial = @mod.fetch('memory_initial', {})[name]
              image = ", initial: #{initial.inspect}" if initial
              @lines << "  memory :#{ident(name)}, depth: #{depth}, width: #{width}#{image}"
            end
            @mod.fetch('writes').each do |name, clk, en, addr, data|
              @lines << "  sync_write :#{ident(name)}, clock: :#{ident(clk)}, enable: :#{ident(en)},"
              @lines << "             addr: :#{ident(addr)}, data: :#{ident(data)}"
            end
          end

          def declare(kind, name, width)
            bits = width.is_a?(String) ? ":#{ident(width)}" : width
            @lines << "  #{kind} :#{ident(name)}#{", width: #{bits}" unless bits == 1}"
          end

          def instances
            @mod.fetch('instances').each do |instance, mod, params, links|
              line = "  instance :#{ident(instance)}, #{Raise.camelize(mod)}"
              params.each do |key, value|
                binding = value.is_a?(String) ? ":#{ident(value)}" : value
                line << ", #{ident(key)}: #{binding}"
              end
              @lines << '' << line
              links.each do |direction, port, wire|
                child = "[:#{ident(instance)}, :#{ident(port)}]"
                parent = ":#{ident(wire)}"
                pair = direction == 'in' ? [parent, child] : [child, parent]
                @lines << "  port #{pair.join(' => ')}"
              end
            end
          end

          def clocked(seq)
            line = "sequential clock: :#{ident(seq.fetch('clock'))}"
            if seq.key?('reset')
              line << ", reset: :#{ident(seq.fetch('reset'))}, reset_active_low: #{seq.fetch('reset_active_low')}"
            end
            %w[reset_values initial_values].each do |key|
              next if seq[key].nil? || seq[key].empty?

              values = seq[key].map { |k, v| "#{ident(k)}: #{number(v)}" }
              line << ",\n             #{key}: { #{values.join(', ')} }"
            end
            assignments(line, seq.fetch('assignments'))
          end

          def assignments(header, updates)
            @locals = {}
            @widths = {}
            @lines << '' << "  #{header} do"
            updates.each do |name, index|
              @target = ident(name).downcase
              code = expression(index, root: true)
              @lines << "    #{ref(name)} <= #{code}"
            end
            @lines << '  end'
          end

          def number(n)
            return n if n.is_a?(String) && @mod.fetch('constants').key?(n)

            n > 255 ? "0x#{n.to_s(16)}" : n.to_s
          end

          def bit_count(width)
            case width
            when Array
              @widths[width] ||= bind_local('width', "[#{width.map { |item| bit_count(item) }.join(', ')}].max")
            when String then "param(:#{ident(width)})"
            else width
            end
          end

          def expression(index, root: false)
            return @locals[index] if @locals.key?(index)

            op, width, *args = @nodes.fetch(index)
            bits = bit_count(width)
            code = choice(index, bits) if op == 'mux'
            code ||= operation(op, bits, args)
            return code if code.length <= 95 || root || %w[signal literal parameter].include?(op)

            # Keep shared paths readable and avoid duplicating large trees in
            # the Ruby parser. This local is an expression, never stored state.
            @locals[index] = bind_local(@target, code)
          end

          def bind_local(prefix, code)
            begin
              @temporary += 1
              key = "_#{prefix}_#{@temporary}"
            end while @declared.include?(key)
            @lines << "    #{key} = #{code}"
            key
          end

          # Group exact comparisons on the same selector into the public
          # case DSL. Keep any overlapping conditions as ordered muxes.
          def choice(index, bits)
            selector = nil
            cases = {}
            while @nodes[index][0] == 'mux'
              _, _, test, yes, no = @nodes[index]
              op, _, signal, constant = @nodes[test]
              break unless op == '==' && @nodes[constant][0] == 'literal'
              break if selector && selector != signal

              key = @nodes[constant][2]
              break if cases.key?(key) || key.negative?

              selector = signal
              cases[key] = [@nodes[constant][3] || number(key), yes]
              index = no
            end
            return if cases.size < 2

            select = expression(selector)
            entries = cases.values.map { |label, value| "      #{label} => #{expression(value)}" }
            fallback = expression(index)
            "case_expr(#{select}, {\n#{entries.join(",\n")}\n    }, default: #{fallback}, width: #{bits})"
          end

          # Joining individually driven slices can produce hundreds of
          # operands. Wrap between operands, preserving one flat cat node.
          def concatenate(args)
            terms = args.map { |arg| expression(arg) }
            inline = "cat(#{terms.join(', ')})"
            return inline if inline.length <= 95

            lines = []
            terms.each do |term|
              if lines.empty? || lines.last.length + 2 + term.length > 95
                lines << term
              else
                lines[-1] = "#{lines.last}, #{term}"
              end
            end
            "cat(\n      #{lines.join(",\n      ")}\n    )"
          end

          def operation(op, bits, args)
            first, second, third = args
            case op
            when 'signal' then ref(first)
            when 'parameter' then "lit(param(:#{ident(first)}), width: #{bits})"
            when 'literal' then "lit(#{second || number(first)}, width: #{bits})"
            when 'resize' then "#{expression(first)}.resize(#{bits})"
            when 'signed_resize' then "#{expression(first)}.resize(#{bits}, signed: true)"
            when 'read' then "mem_read_expr(:#{ident(first)}, #{expression(second)}, width: #{bits})"
            when 'part'
              range = bits == 1 ? second : "#{second + bits - 1}..#{second}"
              "#{expression(first)}[#{range}]"
            when 'mux' then "mux(#{expression(first)}, #{expression(second)}, #{expression(third)})"
            when 'cat' then concatenate(args)
            when 'repeat'
              count = second.is_a?(String) ? "param(:#{ident(second)})" : second
              "#{expression(first)}.replicate(#{count})"
            when 'or', 'and', 'xor' then "reduce_#{op}(#{expression(first)})"
            when '~' then "(~#{expression(first)})"
            when 'xnor' then "(~(#{expression(first)} ^ #{expression(second)}))"
            when 'ule', 'uge', 'slt', 'sgt', 'sle', 'sge', 'shrs', 'divs', 'mods'
              "#{expression(first)}.#{op}(#{expression(second)})"
            when '+', '*'
              "(#{expression(first)} #{op} #{expression(second)}).resize(#{bits})"
            when '&', '|', '^', '-', '/', '%', '<<', '>>', '<', '>', '==', '!='
              "(#{expression(first)} #{op} #{expression(second)})"
            else raise ArgumentError, "Unsupported source operation #{op.inspect}"
            end
          end
        end
      end
    end
  end
end
