# frozen_string_literal: true

require 'circt'
require 'open3'
require 'tmpdir'

module Services
  class Probes < CIRCT::Component
    module_name 'Probes'
    input :i, uint(8)
    output :o, uint(8)
    behavior { o <= read_probe(probe(i)) }
  end

  class Pad < CIRCT::Component
    module_name 'Pad'
    io :a, analog(4)
    io :b, analog(4)
    behavior { attach(a, b) }
  end

  class FormalSequence < CIRCT::Component
    module_name 'FormalSequence'
    clocked!
    input :req, bool
    input :ack, bool
    behavior do
      prop = ltl(req).implies(ltl(ack).delay(1)).clocked_by(clock).disable_iff(reset)
      assert_property(prop, name: :response)
    end
  end

  class Options < CIRCT::Component
    module_name 'Options'
    input :a, uint(8)
    output :result, uint(8)
    behavior do
      result <= plusarg_value(uint(8), 'DATA=%d', default: a)
      property_object(:pins, :Pins, ref: property_path(a))
    end
  end

  class ConstCheck < CIRCT::Component
    module_name 'ConstCheck'
    output :o, uint(8)
    behavior do
      i = wire(:i, const(uint(8)), default: 28)
      o <= i
    end
  end

  class Gate < CIRCT::Component
    module_name 'Gate'
    clocked!
    input :enable, bool
    output :clk, clock
    behavior { clk <= clock_gate(clock, enable) }
  end

  class MuxCell < CIRCT::Component
    module_name 'MuxCell'
    input :a, uint(8)
    input :b, uint(8)
    input :sel, bool
    output :o, uint(8)
    behavior { o <= mux_cell(sel, a, b) }
  end

  class Example < CIRCT::Component
    module_name 'Example'
    input :i, uint(8)
    output :o, uint(8)
    behavior do
      f = i.add_wrap(1).named(:temp)
      o <= f
      dont_touch(f)
      no_dedup
    end
  end

  class Invert < CIRCT::Component
    module_name 'Invert'
    input :a, uint(8)
    output :z, uint(8)
    external :Ones, parameters: {N: 8}
    inline_rtl <<~SV
      module Ones #(parameter N=8)(input [N-1:0] a,output [N-1:0] z);
        assign z = ~a;
      endmodule
    SV
  end

  class Enhanced < CIRCT::Component
    module_name 'Enhanced'
    input :i, uint(8)
    output :o, uint(8)
    output :size, uint(32)
    output :override_enabled, bool
    behavior do
      ext = instance(:u, Invert)
      ext.a <= i
      o <= dpi(:increment, ext.z, returns: uint(8))
      size <= size_of(i)
      override_enabled <= plusarg_test('DEBUG')
    end
  end

  class Diagnostics < CIRCT::Component
    module_name 'Diagnostics'
    clocked!
    input :mode, bool
    input :d, uint(8)
    output :q, uint(8)
    behavior do
      tap = wire(:sample, uint(8), default: d)
      dont_touch(tap)
      attribute(tap, 'keep = "true"')
      p = probe(tap, writable: true, name: :observed)
      force(p, 9, enable: mode)
      release(p, enable: !mode)
      q <= read_probe(p)
      layer(:Debug) { assert(mode, 'debug only', name: :must_enable) }
      property_object(:board, :Board, tag: 'alpha', count: 42, active: true, ratio: 1.25, features: [true, false])
    end
  end

  class DefaultUnit < CIRCT::Component
    module_name 'DefaultUnit'
    input :i, uint(8)
    output :o, uint(8)
    behavior { o <= i }
  end
  class FastUnit < CIRCT::Component
    module_name 'FastUnit'
    input :i, uint(8)
    output :o, uint(8)
    behavior { o <= ~i }
  end

  class Variant < CIRCT::Component
    module_name 'Variant'
    input :i, uint(8)
    output :o, uint(8)
    behavior do
      u = instance_choice(:chosen, default: DefaultUnit, option: :Core, choices: {Fast: FastUnit, Slow: DefaultUnit})
      u.i <= i
      o <= u.o
    end
  end

  class ContractCheck < CIRCT::Component
    module_name 'ContractCheck'
    public_module false
    parameter :invalid, default: false
    input :i, uint(4)
    output :o, uint(4)
    behavior do
      result = contract(~i, name: :result) do |x|
        requires(i < 12)
        ensures(x == (invalid ? i : ~i))
      end
      o <= result
    end
  end

  class Caller < CIRCT::Component
    module_name 'Caller'
    parameter :unrestricted, default: false
    input :i, uint(4)
    output :o, uint(4)
    behavior do
      formal_test :Invert, bound: 4
      child = instance(:inv, ContractCheck)
      child.i <= (unrestricted ? i : i & 7)
      o <= child.o
    end
  end

  class Layered < CIRCT::Component
    module_name 'Layered'
    clocked!
    input :valid, bool
    behavior do
      layer(:Simulation) do
        layer(:Counters) { cover(valid, name: :active) }
        layer(:Checks) { assert(valid, 'valid not asserted') }
      end
    end
  end

  def self.contains(text, *tokens)
    tokens.each { |token| raise "Missing #{token} in #{text.lines.take(12).join}" unless text.include?(token) }
  end

  def self.run(*command)
    text, status = Open3.capture2e(*command)
    raise "#{command.first} failed\n#{text.lines.last(30).join}" unless status.success?
    text
  end

  def self.test
    contains(Probes.export(:firrtl), 'probe(i)', 'read(')
    contains(Probes.to_verilog, 'assign o =')
    contains(Pad.to_verilog, 'alias a = b')
    contains(Options.to_verilog, '$value$plusargs')
    contains(Options.export(:hw_mlir), 'om.path_create reference', 'om.object @Pins')
    contains(ConstCheck.to_verilog, "8'h1C")
    contains(FormalSequence.export(:hw_mlir), 'ltl.delay', 'ltl.implication', 'verif.clocked_assert')
    contains(FormalSequence.to_verilog, 'response: assert property', 'disable iff (reset)', 'req |-> ##1 ack')
    contains(Example.export(:firrtl), 'NoDedupAnnotation', 'DontTouchAnnotation', 'node temp')
    contains(Example.to_verilog, 'temp')
    contains(Gate.export(:hw_mlir), 'seq.clock_gate')
    contains(MuxCell.to_verilog, 'infer_mux_override')
    contains(Diagnostics.export(:firrtl), 'RWProbe<UInt<8>>', 'define observed = rwprobe(sample)', 'force(', 'release(', 'layerblock Debug:', 'class Board')
    contains(Diagnostics.export(:hw_mlir), 'om.class private @Board', 'om.object @Board', 'om.constant "alpha"', 'sv.force', 'sv.release')
    contains(Diagnostics.to_verilog, 'force ', 'release ', 'must_enable', 'keep')
    contains(Variant.export(:firrtl), 'instchoice chosen', 'option Core:')
    contains(Variant.to_verilog, 'targets$Core$Fast', 'targets$Core$Slow')
    contains(Layered.export(:firrtl), 'layer Simulation', 'layer Checks', 'layer Counters')
    contains(Layered.export(:firrtl_mlir), 'firrtl.layer')
    %i[ruby interpreter].each do |backend|
      CIRCT::Test.simulate_raw(Variant, backend: backend, choices: {Core: :Fast}) { |dut| dut.poke(:i, 55).expect(:o, 200) }
      CIRCT::Test.simulate_raw(Variant, backend: backend) { |dut| dut.poke(:i, 55).expect(:o, 55) }
      CIRCT::Test.simulate(Layered, backend: backend, layers: ['Simulation.Counters']) do |dut|
        dut.step
        dut.poke(:valid, 1).step
        raise 'Layer not selected' unless dut.coverage.fetch('active') == 1
      end
      [Enhanced, Diagnostics, ContractCheck].each do |generator|
        begin
          CIRCT::Test.simulate_raw(generator, backend: backend) { raise 'incompatible backend accepted an export-only design' }
        rescue CIRCT::Typed::Unsupported => e
          contains(e.message, backend.to_s, 'export')
        end
      end
    end
    proof = ContractCheck.prove(bound: 4)
    raise proof.inspect unless proof.passed? && proof.bound == 4 && proof.checks.size == 1
    caller = CIRCT::Test.run_test(Caller, :Invert)
    raise caller.inspect unless caller.passed? && caller.checks.size == 2
    misuse = CIRCT::Test.run_test(Caller, :Invert, parameters: {unrestricted: true})
    outcomes = misuse.checks.to_h { |entry| [entry.fetch('test'), entry.fetch('passed')] }
    raise misuse.inspect unless outcomes == {'ContractCheck_CheckContract_0' => true, 'Invert' => false}

    broken = ContractCheck.prove(bound: 4, parameters: {invalid: true})
    raise broken.inspect if broken.passed?
    contains(broken.checks.first.fetch('output'), 'counterexample', 'cycle 0')
    puts 'Checked real contracts and counterexamples, probes, object classes, layers, annotations and instance choices.'

    sv = Enhanced.to_verilog
    contains(sv, 'import "DPI-C"', 'module Ones', '$test$plusargs', 'increment')
    Dir.mktmpdir do |dir|
      Dir.chdir(dir) do
        File.write('forces.sv', Diagnostics.to_verilog + MuxCell.to_verilog + <<~SV)
          module Bench;
            reg clock = 0, mode = 0, reset = 0;
            reg [7:0] d = 8'h04;
            wire [7:0] q;
            Diagnostics dut(.*);
            wire [7:0] selected;
          MuxCell mux(.a(d), .b(q), .sel(mode), .o(selected));
          initial begin
              #1; if (q !== 4) $fatal(1);
              mode = 1; #1; clock=1; #1;
              if (q !== 9 || selected !== d) $fatal(1);
              clock=0; d=17; #1;
              if (q !== 9 || selected !== d) $fatal(1);
              mode=0; #1; clock=1; #1;
              if (q !== 17) $fatal(1);
              $display("PASS force and release");
            end
          endmodule
        SV
        run('iverilog', '-g2012', '-s', 'Bench', '-o', 'forces.vvp', 'forces.sv')
        contains(run('vvp', 'forces.vvp'), 'PASS force and release')
        puts 'Icarus checked the mux cell, force override and release of a live wire.'
        File.write('dut.sv', sv + <<~SV)
          module Harness;
            logic [7:0] i;
            wire [7:0] o;
            wire [31:0] size;
            wire override_enabled;
            Enhanced dut(.*);
            initial begin
              i = 8'h2a;
              #1;
              if (o !== 8'hd6 || size !== 32'd8 || !override_enabled) $fatal(1, "bad DPI or external result");
              $display("PASS external + DPI");
              $finish;
            end
          endmodule
        SV
        File.write('import.cpp', <<~CPP)
          #include "VHarness__Dpi.h"
          extern "C" void increment(char in_0, char* out_0) {
            *out_0 = static_cast<unsigned char>(in_0) + 1;
          }
        CPP
        run('verilator', '--binary', '--timing', '-j', '2', '--top-module', 'Harness', 'dut.sv', 'import.cpp')
        contains(run('./obj_dir/VHarness', '+DEBUG'), 'PASS external + DPI')
      end
    end
    puts 'Verilator executed inline RTL, DPI, plusargs and sizeof.'
  end
end

Services.test if $PROGRAM_NAME == __FILE__
