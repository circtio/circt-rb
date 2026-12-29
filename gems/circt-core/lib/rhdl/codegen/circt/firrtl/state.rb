# frozen_string_literal: true

module RHDL
  module Codegen
    module CIRCT
      module FIRRTL
        # A clocked process has one register for each assigned target. Keep
        # each clock and reset on that register, including when the target
        # backs an output or the module contains several clock domains.
        module State
          private

          attr_reader :state_targets

          def prepare_state
            @state_targets = {}
            @state_presets = {}
            @pending_registers = {}
            @forward_controls = {}
            @mod.regs.each do |reg|
              @state_presets[reg.name.to_s] = reg.initial_value unless reg.initial_value.nil?
            end
            @processes = @processes.map do |process|
              next process unless process.clocked

              origins = {}
              next_values = state_values(process.statements, origins)
              updates = next_values.map do |target, value|
                if @state_targets.key?(target)
                  raise ArgumentError, "Multiple clocked drivers of #{@mod.name}.#{target}"
                end

                bits = @state_targets[target] = width(target)
                @pending_registers[target] = [process, origins[target]]
                if process.reset && process.reset_values.key?(target) && value.is_a?(IR::Mux) && value.width == bits
                  value = value.without_reset_guard(reset_name: process.reset, active_low: process.reset_active_low,
                                                    reset_value: process.reset_values.fetch(target))
                end
                IR::SeqAssign.new(target: target, expr: value, origin: origins[target])
              end
              process.with_statements(updates)
            end
          end

          # Nonblocking reads always refer to the old register. For incomplete
          # assignments the unselected branch retains the earlier update in
          # this process, or the old register if no assignment preceded it.
          def state_values(statements, origins, prior = {})
            updates = {}
            statements.each do |stmt|
              case stmt
              when IR::SeqAssign
                target = stmt.target.to_s
                updates[target] = stmt.expr
                origins[target] = stmt.origin if stmt.origin
              when IR::If
                before = prior.merge(updates)
                yes = state_values(stmt.then_statements, origins, before)
                no = state_values(stmt.else_statements, origins, before)
                (yes.keys | no.keys).each do |target|
                  bits = width(target)
                  hold = before[target] || IR::Signal.new(name: target, width: bits)
                  updates[target] = IR::Mux.new(condition: stmt.condition, width: bits,
                                                when_true: yes.fetch(target, hold), when_false: no.fetch(target, hold))
                end
              else
                raise ArgumentError, "Unsupported FIRRTL clocked statement #{stmt.class}"
              end
            end
            updates
          end

          # A generated clock or reset can refer to a later register. Emit
          # the controlling register first so firtool can also initialize
          # the asynchronous reset when generating SystemVerilog.
          def state_control(raw)
            target = raw.to_s
            if @pending_registers[target] == :active
              # A synchronous reset can read the old value of this register.
              return @forward_controls[target] ||= begin
                wire = fresh("_#{target}_ctrl")
                @lines << "    wire #{wire}: UInt<1>"
                wire
              end
            end
            declare_register(target) if @pending_registers.key?(target)
            signal(target, 1)
          end

          def clock(raw)
            "asClock(#{state_control(raw)})"
          end

          def emit_state_declarations
            state_targets.each_key { |target| declare_register(target) if @pending_registers.key?(target) }
            @forward_controls.each { |raw, id| @lines << "    connect #{id}, #{signal(raw, 1)}" }
          end

          def declare_register(target)
            process, origin = @pending_registers.fetch(target)
            @pending_registers[target] = :active
            reg = name(target)
            bits = state_targets.fetch(target)
            declaration = "#{reg}: UInt<#{bits}>, #{clock(process.clock || 'clk')}"
            if process.reset && process.reset_values.key?(target)
              guard = state_control(process.reset)
              guard = "not(#{guard})" if process.reset_active_low
              guard = "asAsyncReset(#{guard})" if process.reset_kind == :async
              clear = literal(process.reset_values.fetch(target), bits)
              @lines << "    regreset #{declaration}, #{guard}, #{clear}#{loc(origin)}"
            else
              @lines << "    reg #{declaration}#{loc(origin)}"
            end
            @pending_registers.delete(target)
            if @state_presets.key?(target)
              annotate_preset(reg, bits, @state_presets.fetch(target))
            else
              # Constant data still takes effect only on an active edge.
              preserve_storage(reg)
            end
          end

          def emit_state_updates
            @processes.each do |process|
              next unless process.clocked

              process.statements.each do |stmt|
                target = stmt.target
                data = resized(stmt.expr, state_targets.fetch(target))
                @lines << "    connect #{name(target)}, #{data}#{loc(stmt.origin)}"
              end
            end
          end
        end
      end
    end
  end
end
