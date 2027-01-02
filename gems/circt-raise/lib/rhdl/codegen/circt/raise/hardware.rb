# frozen_string_literal: true

require 'rhdl/codegen/circt/native_core'
require_relative 'projection'

module RHDL
  module Codegen
    module CIRCT
      module Raise
        # Map a module and the native projection to Ruby expression objects.
        # Keep graph identity for the printer's shared subexpression locals.
        class Hardware
          attr_reader :plan, :features, :exprs, :bridges, :processes

          def initialize(mod)
            data, @exprs = Projection.new.capture(mod)
            @processes = mod.processes.select(&:clocked)
            hints = {
              register_resets: mod.regs.filter_map do |reg|
                [reg.name, reg.reset_value.to_s] unless reg.reset_value.nil?
              end.to_h,
              directions: mod.instances.to_h do |inst|
                [inst.name, inst.connections.to_h { |c| [c.port_name, c.direction == :out ? 'out' : 'in'] }]
              end
            }
            @plan = NativeCore.request('raise.hw', module: data, hints: hints)
            @plan.fetch('generated').each { |node| @exprs << generated(*node.first) }
            @bridges = @plan.fetch('bridges').map do |bridge|
              IR::Assign.new(target: bridge.fetch('target'), expr: @exprs.fetch(bridge.fetch('expr')))
            end
            @features = {
              sequential: @plan.fetch('sequential'), memory: @plan.fetch('memory'), behavior: @plan.fetch('behavior'),
              behavior_plan: {
                emit: @plan.fetch('emit_behavior'), missing_outputs: @plan.fetch('missing_outputs'),
                assignments: @bridges + @plan.fetch('assignments').map { |i| mod.assigns.fetch(i) }
              }
            }
          end

          private

          def generated(kind, fields)
            width, a, b, c = fields
            case kind
            when 'signal' then IR::Signal.new(name: a, width: width)
            when 'resize' then IR::Resize.new(expr: @exprs.fetch(a), width: width)
            when 'mux'
              IR::Mux.new(condition: @exprs.fetch(a), when_true: @exprs.fetch(b), when_false: @exprs.fetch(c), width: width)
            else raise ArgumentError, "Unknown generated state expression #{kind}"
            end
          end
        end
        private_constant :Hardware
      end
    end
  end
end
