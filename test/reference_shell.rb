# frozen_string_literal: true

# A standalone checkout can run the reference interpreter without the
# sibling native project or even the Ruby compiler and loader entry points.
require 'fileutils'
require 'open3'
require 'rbconfig'
require 'tmpdir'

program = <<~'RUBY'
  # Some IRB releases load Fiddle before evaluating the first line.
  fiddle_loaded = defined?(Fiddle)
  require 'circt/dsl'
  class Inverter < CIRCT::Component
    input :a
    output :y
    behavior { y <= ~a }
  end
  dut = Inverter.new('inv')
  result = [0, 1].map { |bit| dut.set_input(:a, bit); dut.propagate; dut.get_output(:y) }
  class Accumulator < CIRCT::TypedComponent
    input :data, uint(8)
    output :q, uint
    behavior do
      state = reg(:acc, uint(8), init: 0)
      state <= state + data
      q <= state
    end
  end
  typed = Accumulator.new
  typed.reset.poke(:data, 130).step(cycles: 2).expect(:q, 4)
  abort 'reference loaded Fiddle' if defined?(Fiddle) && !fiddle_loaded
  if ENV['RHDL_MINIMAL_RUNTIME'] == '1' && (defined?(CIRCT::Compiler) || defined?(RHDL::Codegen::CIRCT::NativeCore))
    abort 'reference loaded a compiler'
  end
  puts "CIRCT reference #{result.inspect}"
RUBY

Dir.mktmpdir('circt-reference') do |dir|
  paths = %w[circt-core circt-dsl].map do |name|
    lib = File.expand_path("../gems/#{name}/lib", __dir__)
    dest = File.join(dir, name, 'lib')
    Dir.glob('**/*.rb', base: lib).each do |file|
      target = File.join(dest, file)
      FileUtils.mkdir_p(File.dirname(target))
      FileUtils.cp(File.join(lib, file), target)
    end
    dest
  end
  env = { 'RHDL_MINIMAL_RUNTIME' => '1', 'PATH' => '', 'HOME' => dir, 'TERM' => 'dumb' }
  options = { chdir: dir, unsetenv_others: true }
  ruby = RbConfig.ruby
  includes = ['-I', paths.join(File::PATH_SEPARATOR)]
  expected = 'CIRCT reference [1, 0]'
  # First try ordinary Ruby with the SDK files but no circt-host checkout.
  # The compiler facade may load, the shared library must stay unloaded.
  out, err, status = Open3.capture3(env.merge('RHDL_MINIMAL_RUNTIME' => nil), ruby, *includes, '-e', program, **options)
  abort "Standalone SDK failed\n#{out}#{err}" unless status.success? && out.strip == expected
  puts 'Verified Ruby DSL before cloning the shared compiler.'

  # An uninitialized submodule is a directory even before it contains files.
  # The DSL can still run, but the source installer must reject the checkout.
  native = File.join(paths.first, 'rhdl/codegen/circt/native')
  FileUtils.mkdir_p(native)
  partial = program + <<~'RUBY'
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
    out, err, status = Open3.capture3(env.merge('RHDL_MINIMAL_RUNTIME' => nil), ruby, *includes, '-e', partial, **options)
    abort "DSL with #{state} compiler checkout failed\n#{out}#{err}" unless status.success? && out.strip == expected
  end
  puts 'Verified Ruby DSL with an empty or partial compiler checkout.'

  # Minimal mode also works with the compiler implementation removed.
  %w[circt/core.rb circt/verifier.rb rhdl/codegen.rb].each { |file| FileUtils.rm_f(File.join(paths.first, file)) }
  Dir.glob('rhdl/codegen/**/*.rb', base: paths.first).each do |file|
    FileUtils.rm_f(File.join(paths.first, file)) unless file == 'rhdl/codegen/circt/ir.rb'
  end
  script = "abort 'unexpected RubyGems activation' if defined?(Gem)\n" + program
  out, err, status = Open3.capture3(env, ruby, '--disable-gems', *includes, '-e', script, **options)
  abort "Reference Ruby failed\n#{out}#{err}" unless status.success? && out.strip == expected
  puts 'Verified standalone Ruby without RubyGems or compiler sources.'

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
