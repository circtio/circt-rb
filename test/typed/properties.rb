# frozen_string_literal: true

require 'circt'

class ProtocolProperties < CIRCT::Component
  module_name 'ProtocolProperties'
  clocked!
  input :req, bool
  input :ack, bool
  behavior do
    with_disable(:never) { assert_property(!req | ack, name: :handshake) }
    start = ltl(req)
    response = ltl(ack)
    assert_property(start.implies_next(response).clocked_by(clock), name: :next_ack)
    cover_property(start.delay_range(1, 4).clocked_by(clock), name: :window)
    cover_property(start.delay_at_least(3).clocked_by(clock), name: :later)
    cover_property(start.repeat_range(2, 3).clocked_by(clock), name: :several)
    cover_property(start.repeat_at_least(2).clocked_by(clock), name: :repeated)
    cover_property(start.goto_repeat(1, more: 2).clocked_by(clock), name: :occurs)
    cover_property(start.non_consecutive_repeat(1).clocked_by(clock), name: :anywhere)
    assert_property(start.implies(response.eventually).clocked_by(clock), name: :eventual)
    assume_property((start | response).always.clocked_by(clock), name: :active)
    cover_property(start.delay_range(1, 2).intersect(response.delay_range(1, 3)).clocked_by(clock), name: :both)
    assert_property(start.until_(response).clocked_by(clock), name: :hold)
    assert_property(start.past(1, clock: clock).implies(response).clocked_by(clock), name: :ack_previous)
  end
end

class ObserveX < CIRCT::Component
  module_name 'ObserveX'
  input :data, uint(4)
  output :unknown, bool
  behavior { unknown <= is_unknown(data) }
end

class BadWindow < CIRCT::Component
  module_name 'BadWindow'
  clocked!
  input :data, bool
  behavior { cover_property(ltl(data).delay_range(2, 1)) }
end

begin
  BadWindow.elaborate
  raise 'Invalid temporal interval was accepted'
rescue CIRCT::Typed::Error => e
  raise unless e.message.include?('interval')
end

begin
  ObserveX.new
  raise 'Cannot test X in a two-state session'
rescue CIRCT::Typed::Unsupported => e
  raise unless e.message.include?('circt_isX')
end

fir = ProtocolProperties.export(:firrtl)
raise 'missing disable until reset' unless fir.include?('circt_has_been_reset')
ir = ProtocolProperties.export(:hw_mlir)
sv = ProtocolProperties.to_verilog
CIRCT::Test.file_check(ir, <<~CHECK)
  CHECK-LABEL: hw.module @ProtocolProperties
  CHECK-DAG: ltl.implication
  CHECK-DAG: ltl.delay
  CHECK-DAG: ltl.repeat
  CHECK-DAG: ltl.goto_repeat
  CHECK-DAG: ltl.non_consecutive_repeat
  CHECK-DAG: ltl.eventually
  CHECK-DAG: ltl.until
  CHECK-DAG: ltl.intersect
  CHECK-DAG: ltl.past
  CHECK-DAG: verif.clocked_assert
  CHECK-DAG: verif.clocked_assume
  CHECK-DAG: verif.clocked_cover
CHECK
CIRCT::Test.file_check(sv, <<~CHECK, prefix: 'SV')
  SV-LABEL: module ProtocolProperties
  SV-DAG: handshake: assert property (@(posedge clock) ~req | ack)
  SV-DAG: next_ack: assert property
  SV-DAG: window: cover property
  SV-DAG: ##[1:4]
  SV-DAG: ##[3:$]
  SV-DAG: [*2:3]
  SV-DAG: active: assume property
  SV-DAG: <= req;
  SV-DAG: ack_previous: assert property (@(posedge clock) disable iff ({{[a-zA-Z0-9_]+}}) ~{{[a-zA-Z0-9_]+}} | ack)
CHECK
begin
  CIRCT::Test.file_check(sv, 'CHECK: deliberately_absent')
  raise 'FileCheck mismatch passed'
rescue CIRCT::Test::Failure => e
  raise unless e.message.include?('deliberately_absent')
end

CIRCT::Test.with_directory do |dir|
  properties = File.join(dir, 'protocol.sv')
  File.write(properties, sv)
  system('circt-verilog', '--lint-only', properties, exception: true)
  source = File.join(dir, 'unknown.sv')
  binary = File.join(dir, 'unknown')
  File.write(source, ObserveX.to_verilog + <<~SV)
    module tb;
      reg [3:0] data;
      wire unknown;
      ObserveX dut(.data(data), .unknown(unknown));
      initial begin
        data = 4'b1010; #1; if (unknown !== 0) $fatal;
        data = 4'b1x10; #1; if (unknown !== 1) $fatal;
        data = 4'b10z0; #1; if (unknown !== 1) $fatal;
      end
    endmodule
  SV
  system('iverilog', '-g2012', '-s', 'tb', '-o', binary, source, exception: true)
  system('vvp', binary, exception: true)
end
puts 'Checked temporal properties, FileCheck failures and RTL-only unknown-value detection.'
