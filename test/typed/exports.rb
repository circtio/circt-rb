# frozen_string_literal: true

require 'circt'
require 'open3'

# Exercise filenames formatted from hardware data. Printing and flushing
# the same file forces CIRCT to lower two uses of the same string.
class FileLogger < CIRCT::Component
  module_name 'FileLogger'
  clocked!
  input :channel, uint(2)
  input :delta, sint(8)
  input :valid, bool
  behavior do
    trace = sim_log('trace-%0d.log', channel)
    with_disable(:before_reset) do
      when_(valid) do
        trace.printf("delta=%0d [%x]\n", delta, delta)
        trace.flush
      end
    end
  end
end

def run_in(dir, *args)
  output, status = Open3.capture2e(*args, chdir: dir)
  raise "#{args.first} failed\n#{output}" unless status.success?
end

def test_logger
  CIRCT::Test.with_directory do |dir|
    sv = FileLogger.to_verilog
    raise unless sv.include?('$fflush') && sv.include?('$sformatf')
    File.write(File.join(dir, 'logger.sv'), sv + <<~SV)

      module Bench;
        bit clock, reset, valid;
        bit [1:0] channel;
        bit signed [7:0] delta;
        FileLogger dut (.*);
        task tick;
          #1 clock = 1;
          #1 clock = 0;
        endtask
        initial begin
          valid = 1;
          tick;
          reset = 1;
          tick;
          reset = 0;
          delta = -6;
          channel = 1;
          tick;
          delta = 7;
          channel = 3;
          tick;
          valid = 0;
          tick;
          $finish;
        end
      endmodule
    SV
    run_in(dir, 'verilator', '--binary', '--timing', '-j', '2', '--top-module', 'Bench', '-Wno-fatal', 'logger.sv')
    run_in(dir, File.join(dir, 'obj_dir', 'VBench'))
    outputs = Dir.glob('trace-*.log', base: dir).to_h { |n| [n, File.read(File.join(dir, n))] }
    expected = {"trace-1.log" => "delta=-6 [fa]\n", "trace-3.log" => "delta=7 [07]\n"}
    raise "Wrong log files #{outputs.inspect}" unless outputs == expected
    puts 'Verilator checked dynamic file names, signed output, flush and reset gating.'
  end
end
test_logger if ARGV.empty? || ARGV.include?('logging')

class ExportCell < CIRCT::Component
  module_name 'ExportCell'
  public_module
  input :d, uint(4)
  output :q, uint(4)
  behavior do
    dedup_group :pipelines
    q <= ~d
  end
end

class ParametrizedIP < CIRCT::Component
  module_name 'ParametrizedIP'
  external :Box, parameters: {MASK: raw_param("8'hab"), LARGE: (1 << 70) + 3, GAIN: 1.5, LABEL: 'port'}
  input :d, uint(4)
  output :q, uint(4)
end

class ExportBoard < CIRCT::Component
  module_name 'ExportBoard'
  input :payload, uint(4)
  output :result, uint(4)
  behavior do
    with_module_prefix(:Board) do
      stage = instance(:stage, ExportCell)
      stage.d <= payload
      e = instance(:external, ParametrizedIP)
      e.d <= stage.q
      result <= e.q
    end
  end
end

class MarkerBench < CIRCT::Test::Harness
  module_name 'MarkerBench'
  test do
    done <= !init
    success <= true
    simulation_test :Immediate, max_cycles: 3, matrix: [1, 'abc', {ratio: 1.25}]
    formal_test :Correct, bound: 2
  end
end

def test_exports
  fir = ExportBoard.export(:firrtl)
  raise fir unless fir.include?("public module Board_ExportCell:") && fir.include?('DedupGroupAnnotation')
  raise fir unless fir.include?('parameter LARGE = 1180591620717411303427')
  sv = ExportBoard.to_verilog
  raise sv unless sv.include?('module Board_ExportCell') && sv.include?("8'hab") && sv.include?('Box #') &&
    sv.include?(".LARGE(128'd1180591620717411303427)")
  designs = MarkerBench.elaborate
  raise unless designs.tests.map { |t| t[:name] } == %i[Immediate Correct]
  hw = MarkerBench.export(:hw_mlir)
  raise hw unless hw.include?('verif.simulation @Immediate') && hw.include?('verif.formal @Correct') &&
    hw.include?('matrix = [1 : ui32, "abc", {ratio = 1.250000e+00 : f64}]')
  raise unless MarkerBench.to_verilog.include?('module Immediate')
  puts 'Checked public module names, external parameters and simulation and formal test markers.'
end
test_exports if ARGV.empty? || ARGV.include?('export')
