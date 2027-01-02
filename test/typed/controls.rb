# frozen_string_literal: true

require 'circt' if ENV['BACKENDS']
require 'circt/test'
require 'stringio'

class LogWriter < CIRCT::Component
  clocked!
  input :channel, uint(2)
  input :delta, sint(8)
  input :valid, bool
  input :pause, bool
  behavior do
    trace = sim_log('trace-%0d.log', channel)
    with_disable(:before_reset) do
      when_(valid) do
        trace.printf("[%T %m %n] %0d %x %0b %4d %c %%\n", delta, delta, delta, channel, delta, channel + 64)
        trace.flush
      end
      cover(valid, name: :post)
      with_disable(:never) { cover(valid, name: :all) }
      cover(valid, name: :restored)
    end
    with_disable(pause) { cover(valid, name: :enabled) }
    printf("d=%0d\n", delta, enable: valid)
  end
end

class LogBench < CIRCT::Component
  clocked!
  input :message, bundle(channel: uint(2), delta: sint(8), valid: bool, pause: bool)
  behavior do
    writer = instance(:writer, LogWriter)
    message.type.keys.each { |key| writer[key] <= message[key] }
  end
end

class RecordingLog < StringIO
  def flush
    @flushes = flushes + 1
    super
  end
  def flushes = @flushes || 0
end

def check_controls(backend)
  logs = {'trace-1.log' => RecordingLog.new, 'trace-3.log' => RecordingLog.new}
  stream = StringIO.new
  CIRCT::Test.simulate_raw(LogBench, backend: backend, log: stream, logs: logs) do |dut|
    dut.poke(:message, {channel: 1, delta: -6, valid: true, pause: false}).step
    raise 'printed before reset' unless logs.values.all? { |log| log.string.empty? }
    dut.reset
    dut.step
    dut.poke(:message, {channel: 3, delta: 7, valid: true, pause: true}).step
    dut.poke([:message, :valid], false).step
    counts = {'writer.all' => 4, 'writer.post' => 2, 'writer.restored' => 2, 'writer.enabled' => 3}
    raise dut.coverage.inspect unless dut.coverage == counts
    raise stream.string.inspect unless stream.string == "d=-6\nd=-6\nd=7\n"
    raise unless logs.values.map(&:flushes) == [1, 1]
    expected = ["[3 #{LogBench.module_name}.writer delta] -6 fa 1   -6 A %\n", "[4 #{LogBench.module_name}.writer delta] 7 07 11    7 C %\n"]
    raise logs.values.map(&:string).inspect unless logs.values.map(&:string) == expected
  end
  CIRCT::Test.simulate(LogBench, backend: backend, log: stream) do |dut|
    dut.poke(:message, valid: true, delta: 1, channel: 0, pause: false).step
    raise 'Tried to open an unspecified file'
  end
rescue CIRCT::Typed::Failure => e
  raise unless e.message.include?('No log sink') && e.message.include?('trace-0.log')
  puts "Checked nested disable scopes, signed formats, log routing and flush on #{backend}."
end

[-> { with_disable(:wrong) {} }, -> { printf('%d %x', lit(1)) },
 -> { printf('%04d', lit(0)) }, -> { printf('%q') }].each do |job|
  begin
    Class.new(CIRCT::Component) do
      clocked!
      behavior(&job)
    end.elaborate
    raise 'Accepted an invalid check'
  rescue CIRCT::Typed::Error
  end
end

ENV.fetch('BACKENDS', 'ruby').split(',').each { |backend| check_controls(backend.to_sym) }
