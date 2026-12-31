# frozen_string_literal: true

require_relative 'ir'

module RHDL
  module Codegen
    module CIRCT
      # Lazy compatibility objects for Ruby inspection, code generation and
      # schematics. The core already resolved SSA, memories and feedback.
      class TypedView
        class Unsupported < ArgumentError
          attr_reader :operation

          def initialize(message, operation: nil)
            @operation = operation || message[/\A\S+ (\S+) at /, 1]
            super(message)
          end
        end

        def self.lower(design, prefix: '')
          design.flat(prefix: prefix)
        end

        def self.decode(units)
          ports = units.to_h do |unit|
            [unit.fetch('name'), unit.fetch('ports').to_h { |port| [port.fetch('name'), port] }]
          end
          units.map { |unit| new(ports).decode(unit) }
        end

        def initialize(ports)
          @ports = ports
          @exprs = []
          @resets = {}
        end

        def decode(unit)
          unit.fetch('exprs').each { |item| @exprs << expression(*item.first) }
          processes = unit.fetch('processes').map { |p| process(p) }
          IR::ModuleOp.new(
            name: unit.fetch('name'), parameters: parameters(unit),
            ports: unit.fetch('ports').map do |p|
              IR::Port.new(name: p.fetch('name'), width: p.fetch('width'), direction: p.fetch('direction').to_sym)
            end,
            nets: unit.fetch('nets').map { |net| IR::Net.new(name: net.fetch('name'), width: net.fetch('width')) },
            regs: unit.fetch('regs').map do |reg|
              name = reg.fetch('name')
              IR::Reg.new(name: name, width: reg.fetch('width'), initial_value: reg['preset']&.to_i, reset_value: @resets[name])
            end,
            assigns: unit.fetch('assigns').map do |a|
              IR::Assign.new(target: a.fetch('target'), expr: @exprs.fetch(a.fetch('expr')))
            end,
            processes: processes, instances: unit.fetch('instances').map { |i| instance(i) },
            memories: unit.fetch('memories').map do |m|
              image = m.fetch('initial_data')
              IR::Memory.new(name: m.fetch('name'), width: m.fetch('width'), depth: m.fetch('depth'),
                             initial_data: image.empty? ? nil : image.map(&:to_i))
            end,
            write_ports: unit.fetch('write_ports').map do |p|
              IR::MemoryWritePort.new(memory: p.fetch('memory'), clock: p.fetch('clock'),
                                      addr: @exprs.fetch(p.fetch('addr')), data: @exprs.fetch(p.fetch('data')),
                                      enable: @exprs.fetch(p.fetch('enable')))
            end
          )
        end

        private

        def parameters(object)
          object.fetch('parameters').to_h { |name, encoded| [name.to_sym, JSON.parse(encoded)] }
        end

        def process(p)
          reset_values = p.fetch('reset_values').transform_values(&:to_i)
          @resets.merge!(reset_values)
          statements = p.fetch('statements').map do |item|
            a = item.fetch('assign')
            IR::SeqAssign.new(target: a.fetch('target'), expr: @exprs.fetch(a.fetch('expr')))
          end
          IR::Process.new(name: statements.first.target, clock: p.fetch('clock'), clocked: true,
                          reset: p['reset'], reset_kind: p.fetch('reset_kind').to_sym,
                          reset_active_low: p.fetch('reset_active_low'), reset_values: reset_values,
                          statements: statements)
        end

        def instance(i)
          target = i.fetch('module_name')
          connections = i.fetch('connections').map do |name, value|
            port = @ports.dig(target, name)
            input = value.is_a?(Integer)
            signal = input ? @exprs.fetch(value) : value
            IR::PortConnection.new(port_name: name, signal: signal, direction: input ? :in : :out,
                                   width: port ? port.fetch('width') : (signal.width if input))
          end
          IR::Instance.new(name: i.fetch('name'), module_name: target, connections: connections, parameters: parameters(i))
        end

        def expression(kind, fields)
          width, x, y, z = fields
          case kind
          when 'signal' then IR::Signal.new(name: x, width: width)
          when 'literal' then IR::Literal.new(value: Integer(x, 10), width: width)
          when 'unary' then IR::UnaryOp.new(op: x.to_sym, operand: @exprs.fetch(y), width: width)
          when 'binary'
            IR::BinaryOp.new(op: x.to_sym, left: @exprs.fetch(y), right: @exprs.fetch(z), width: width)
          when 'mux'
            IR::Mux.new(condition: @exprs.fetch(x), when_true: @exprs.fetch(y), when_false: @exprs.fetch(z), width: width)
          when 'slice' then IR::Slice.new(base: @exprs.fetch(x), range: y..(y + width - 1), width: width)
          when 'concat' then IR::Concat.new(parts: x.map { |part| @exprs.fetch(part) }, width: width)
          when 'resize' then IR::Resize.new(expr: @exprs.fetch(x), width: width)
          when 'memory_read' then IR::MemoryRead.new(memory: x, addr: @exprs.fetch(y), width: width)
          else raise Unsupported, "Unknown native projection #{kind}"
          end
        end
      end
    end
  end
end
