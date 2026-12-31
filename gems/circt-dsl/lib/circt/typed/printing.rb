# frozen_string_literal: true

module CIRCT
  module Typed
    # Resolve names at elaboration. Numeric fields keep their signed type
    # until printing, even though a compiled monitor captures physical bits.
    class PrintFormat
      SPECIFIER = /%(?:[%mTnNc]|(?:0|[1-9]\d*)?[bdhx])/
      attr_reader :text, :fields

      def initialize(owner, format, values)
        unless format.is_a?(String) && !format.gsub(SPECIFIER, '').include?('%')
          raise Error, "Invalid print format #{format.inspect}"
        end
        index = 0
        @fields = []
        @text = format.gsub(SPECIFIER) do |part|
          next part if %w[%% %T %m].include?(part)
          raise Error, 'Missing print argument' if index >= values.size
          v = owner.coerce_value(values[index])
          index += 1
          if %w[%n %N].include?(part)
            root = owner.items.fetch(v.root).fetch(:name) { raise Error, 'Name the value before printing its name' }
            path = [root, *v.path]
            next part == '%n' ? path.last.to_s : path.join('.')
          end
          raise Error, 'Expected integer print argument' unless v.type.integer?
          raise Error, 'Print field is too large' if part[1...-1].to_i > 1_048_576
          @fields << v
          part.tr('h', 'x')
        end.freeze
        raise Error, 'Unexpected print arguments' unless index == values.length
        @fields.freeze
        freeze
      end

      def firrtl
        text.gsub(SPECIFIER) do |part|
          case part
          when '%m' then '{{HierarchicalModuleName}}'
          when '%T' then '{{SimulationTime}}'
          else part
          end
        end
      end

      def render(values, path, cycle)
        i = -1
        text.gsub(SPECIFIER) do |part|
          case part
          when '%%' then '%'
          when '%m' then path
          when '%T' then cycle.to_s
          else
            i += 1
            value = values.next
            raise UnknownValue, "#{path} prints an undefined value" if value.nil?
            render_value(part, fields.fetch(i).type, value)
          end
        end
      end

      private

      def render_value(part, type, value)
        unsigned = value & ((1 << type.width) - 1)
        width = part[1...-1]
        case part[-1]
        when 'd'
          size = type.signed? ? (-(1 << (type.width - 1))).to_s.length : ((1 << type.width) - 1).to_s.length
          type.cast(value).to_s.rjust(width.empty? ? size : width.to_i)
        when 'c' then (unsigned & 255).chr
        when 'x', 'b'
          hex = part.end_with?('x')
          size = hex ? (type.width + 3) / 4 : type.width
          unsigned.to_s(hex ? 16 : 2).rjust(width.empty? ? size : width.to_i, '0')
        end
      end
    end

    class SimLog
      def initialize(owner, file)
        @owner, @file = owner, file
      end

      def printf(format, *values, **options)
        @owner.print_event(:printf, @file, PrintFormat.new(@owner, format, values), **options)
      end

      def flush(**options)
        @owner.print_event(:flush, @file, nil, **options)
      end
    end

    class Definition
      def sim_log(filename = nil, *args)
        raise Error, 'Expected a log filename' if filename.nil? && !args.empty?
        SimLog.new(self, filename && PrintFormat.new(self, filename, args))
      end

      def printf(format, *values, **options)
        sim_log.printf(format, *values, **options)
      end

      def print_event(kind, file, message, **options)
        args = [file, message].compact.flat_map { |fmt| fmt.fields.map(&:id) }
        verification(kind, args: args, display: message, filename: file, **options)
      end
    end

    module PortAccess
      def print_monitor(event, values)
        path = [definition.name, *event[:name].split('.')[0...-1]].join('.')
        args = values.each
        sink = @log || $stdout
        if (format = event[:filename])
          file = format.render(args, path, cycle)
          sink = @logs && @logs[file]
          raise Failure, "#{context} No log sink for #{file.inspect}" unless sink
        end
        if event[:kind] == :flush
          sink.flush
        else
          sink.write(event.fetch(:display).render(args, path, cycle))
        end
      end
    end
  end
end
