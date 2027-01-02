# frozen_string_literal: true

# This test runs even from a standalone SDK checkout, without its native
# sibling projects. Build and install the pure Ruby gems one at a time.
require 'open3'
require 'rbconfig'
require_relative 'consumer'

declarations = <<~'RUBY'
  require 'circt/dsl'

  class Inverter < CIRCT::Component
    input :a
    output :y
    behavior { y <= ~a }
  end
  class Accumulator < CIRCT::Component
    clocked!
    input :data, uint(8)
    output :q, uint
    behavior do
      state = reg(:acc, uint(8), init: 0)
      state <= state.add_wrap(data)
      q <= state
    end
  end
RUBY

frontend = declarations + <<~'RUBY'
  abort 'Frontend did not elaborate' unless Accumulator.elaborate.ports.key?(:q)
  abort 'Frontend loaded the interpreter' if defined?(CIRCT::Typed::Frame) || defined?(CIRCT::Sim::Simulator)
  abort 'Frontend loaded the compiler' if defined?(CIRCT::Compiler) || defined?(RHDL::Codegen)
  begin
    CIRCT.compile(Inverter, frontend: :ruby)
    abort 'Compiled without installing circt-core'
  rescue LoadError => error
    raise unless error.message.include?('circt-core')
  end
  [Inverter, Accumulator].each do |component|
    {new: 'circt-sim-ruby', to_circt_design: 'circt-core'}.each do |method, gem|
      begin
        component.public_send(method)
        abort "Ran #{method} without installing #{gem}"
      rescue LoadError => error
        raise unless error.message.include?(gem)
      end
    end
  end
RUBY

program = <<~'RUBY'
  # IRB itself may have loaded Fiddle before evaluating the first line.
  fiddle_loaded = defined?(Fiddle)
  require 'circt/sim/ruby'
RUBY
program += declarations + <<~'RUBY'
  dut = Inverter.new('inv')
  result = [0, 1].map { |bit| dut.set_input(:a, bit); dut.propagate; dut.get_output(:y) }
  raise 'Incorrect truth table' unless result == [1, 0]
  typed = Accumulator.new
  typed.reset.poke(:data, 130).step(cycles: 2).expect(:q, 4)
  abort 'Reference loaded Fiddle' if defined?(Fiddle) && !fiddle_loaded
  abort 'Reference loaded a compiler' if defined?(CIRCT::Compiler) || defined?(RHDL::Codegen) || defined?(RHDL::Synth)
  abort 'Reference loaded a compiled simulator' if defined?(CIRCT::Session)
  puts "CIRCT reference #{result.inspect}"
RUBY

PackageConsumer.with_home([]) do |home, installed|
  env = { 'PATH' => '', 'HOME' => home, 'TERM' => 'dumb' }
  options = { chdir: home, unsetenv_others: true }
  ruby = RbConfig.ruby
  expected = 'CIRCT reference [1, 0]'
  paths = %w[circt-support circt-dsl].map do |name|
    File.join(PackageConsumer.install_local(name, home).full_gem_path, 'lib')
  end
  system(env.merge(installed), ruby, '-e', frontend, **options, exception: true)
  puts 'Verified declaration and elaboration with the frontend alone.'

  spec = PackageConsumer.install_local('circt-sim-ruby', home)
  paths << File.join(spec.full_gem_path, 'lib')
  includes = ['-I', paths.join(File::PATH_SEPARATOR)]
  out, err, status = Open3.capture3(env.merge(installed), ruby, '-e', program, **options)
  abort "Standalone simulator failed\n#{out}#{err}" unless status.success? && out.strip == expected
  puts 'Verified installed circt-sim-ruby with only its two pure Ruby dependencies.'

  # A missing graph gem and a host-only model are different cases. This
  # installation has only the three pure Ruby packages, with RubyGems active.
  selection = declarations + <<~'RUBY'
    class Peripheral < CIRCT::Component
      output :q
      def propagate = out_set(:q, 1)
    end
    raise 'Missing software simulator' unless Peripheral.new.backend == :ruby
    2.times do
      begin
        Inverter.new
        abort 'Missing Rust interpreter silently ran hardware in Ruby'
      rescue LoadError => error
        raise unless error.message.include?('circt-graph-interpreter')
      end
    end
    Inverter.new(backend: :ruby).poke(:a, 0).expect(:y, 1)
  RUBY
  system(env.merge(installed), ruby, '-e', selection, **options, exception: true)
  puts 'Verified explicit reference selection when the graph gem is absent.'

  # Preserve lazy loading for existing Ruby programs that require just the DSL.
  script = "abort 'unexpected RubyGems activation' if defined?(Gem)\n" + program.sub("require 'circt/sim/ruby'", '')
  out, err, status = Open3.capture3(env, ruby, '--disable-gems', *includes, '-e', script, **options)
  abort "Reference Ruby failed\n#{out}#{err}" unless status.success? && out.strip == expected
  puts 'Verified lazy Ruby simulation without RubyGems, compiler sources or tool binaries.'
  system(env, ruby, '--disable-gems', *includes, File.join(__dir__, 'reference_runtime.rb'), **options, exception: true)

  # A partial checkout must still reject incomplete compiler sources on use.
  compiler = File.join(home, 'compiler')
  lib = File.expand_path('../gems/circt-core/lib', __dir__)
  Dir.glob('**/*.rb', base: lib).each do |file|
    target = File.join(compiler, file)
    FileUtils.mkdir_p(File.dirname(target))
    FileUtils.cp(File.join(lib, file), target)
  end
  native = File.join(compiler, 'rhdl/codegen/circt/native')
  FileUtils.mkdir_p(native)
  partial = program + <<~'RUBY'
    require 'circt/core'
    abort 'Advertised incomplete compiler inputs' unless CIRCT::Host::SOURCES.empty?
    begin
      CIRCT::NativeCore.sources
      abort 'Accepted an incomplete source build'
    rescue ArgumentError => e
      raise unless e.message.include?('Check out circt-host')
    end
  RUBY
  %w[empty partial].each do |state|
    if state == 'partial'
      %w[Cargo.lock Cargo.toml].each { |name| FileUtils.touch(File.join(native, name)) }
    end
    out, err, status = Open3.capture3(env, ruby, *includes, '-I', compiler, '-e', partial, **options)
    abort "DSL with #{state} compiler checkout failed\n#{out}#{err}" unless status.success? && out.strip == expected
  end
  puts 'Verified Ruby simulation with an empty or partial compiler checkout.'

  # IRB itself uses RubyGems. Do not add it as a dependency on minimal Ruby
  # installations. Fail on startup errors in an installed IRB.
  shell = <<~'RUBY'
    begin
      require 'irb'
    rescue LoadError => e
      raise unless e.path == 'irb'

      exit 77
    end
    IRB.start
  RUBY
  out, err, status = Open3.capture3(env, ruby, *includes, '-e', shell, stdin_data: program, **options)
  if status.exitstatus == 77
    puts 'IRB unavailable in this Ruby installation.'
  else
    abort "Reference IRB failed\n#{out}#{err}" unless status.success? && out.lines.any? { |line| line.strip == expected }
    puts 'Verified IRB with no compiler sources or Fiddle dependency from the DSL.'
  end
end
