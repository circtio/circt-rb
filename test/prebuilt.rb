# frozen_string_literal: true

# Install the platform gem into a new home, then exercise it with a compiler
# toolchain on PATH and no build tools. A missing binary must be a hard error.
require 'fileutils'
require 'rubygems/installer'
require 'tmpdir'
require_relative 'consumer'

package = File.expand_path(ARGV.fetch(0))
spec = Gem::Package.new(package).spec
abort 'Expected a native platform' unless spec.platform == Gem::Platform.local
abort 'Build sources in binary package' if spec.files.any? { |s| s.end_with?('.rs') || s.include?('/target/') }

external = spec.runtime_dependencies.filter_map do |dep|
  Gem::Specification.find_by_name(dep.name, dep.requirement) unless dep.name == 'circt-support'
end
PackageConsumer.with_home(external) do |home, env|
  PackageConsumer.install_local('circt-support', home)
  installed = Gem::Installer.at(package, install_dir: home).install
  root = File.join(installed.full_gem_path, 'lib/circt/native')
  dir = File.join(ENV.fetch('CIRCT_ROOT'), 'bin')
  env.merge!('CIRCT_HOST_BIN' => nil, 'CARGO' => '/no/cargo', 'CXX' => '/no/cxx', 'PATH' => dir,
             'XDG_CACHE_HOME' => File.join(home, 'cache'), 'LD_LIBRARY_PATH' => nil, 'DYLD_LIBRARY_PATH' => nil)
  program = <<~'RUBY'
    require 'circt/core'
    input = <<~FIR
      FIRRTL version 5.1.0
      circuit Sum:
        public module Sum:
          input a: UInt<8>
          input b: UInt<8>
          output out: UInt<9>
          connect out, add(a, b)
    FIR
    design = CIRCT.compile(input, frontend: :firrtl)
    abort 'Wrong compiler' unless File.identical?(CIRCT::NativeCore.bin_dir, ARGV.fetch(0))
    abort 'Wrong result' unless design.interface.last.width == 9 && design.firrtl == input
    abort 'Broken projection' unless design.operations.any? { |op| op.name == 'comb.add' }
    abort 'Missing plan' unless design.native_plan(backend: :interpreter, target: 'native', model_id: nil).start_with?('RHDP')
  RUBY
  system(env, RbConfig.ruby, '-e', program, root, chdir: home, exception: true)
  PackageConsumer.install_local('circt-dsl', home)
  system(env, RbConfig.ruby, File.join(__dir__, 'compiler_frontends.rb'), '--isolated', chdir: home, exception: true)
  abort 'Compiled from source' if File.directory?(File.join(home, 'cache/rhdl/host'))
  program = <<~'RUBY'
    require 'circt/core'
    begin
      CIRCT::NativeCore.bin_dir
      abort 'Accepted a modified file'
    rescue RuntimeError => e
      raise unless e.message.include?('digest')
    end
  RUBY
  %w[circt-worker circtio.h].each do |name|
    path = File.join(root, name)
    size = File.size(path)
    File.open(path, 'ab') { |f| f.write('damaged') }
    system(env, RbConfig.ruby, '-e', program, chdir: home, exception: true)
    File.truncate(path, size)
  end
  puts "Verified packaged #{spec.file_name} without build tools and rejected changed workers and headers."
end
