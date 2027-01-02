# frozen_string_literal: true

require 'fileutils'
require 'rbconfig'
require 'tmpdir'

# RubyGems supplies a temporary sitearchdir. Only copy the shared library
# into it, never the build cache or host-specific paths.
unless ARGV.first == '--install'
  File.write('Makefile', <<~MAKE)
    all:
    clean:
    install:
    \t"#{RbConfig.ruby}" --disable-gems extconf.rb --install "$(sitearchdir)"
  MAKE
  exit
end

dest = ARGV.fetch(1)
abort 'Missing RubyGems extension directory' if dest.empty?
FileUtils.mkdir_p(dest)
name = case RbConfig::CONFIG['host_os']
       when /darwin/ then 'libcirct_graph_interpreter.dylib'
       when /mingw|mswin/ then 'circt_graph_interpreter.dll'
       else 'libcirct_graph_interpreter.so'
       end
Dir.mktmpdir('circt-graph') do |tmp|
  library = ENV['CIRCT_GRAPH_LIBRARY']
  unless library
    cargo = ENV.fetch('CARGO', 'cargo')
    args = [cargo, 'build', '--lib', '--release', '--locked', '--target-dir', tmp]
    unless system(*args, '--offline')
      abort 'Install Rust and Cargo or provide CIRCT_GRAPH_LIBRARY' unless system(*args)
    end
    library = File.join(tmp, 'release', name)
  end
  FileUtils.install(library, File.join(dest, name), mode: 0o755)
end
