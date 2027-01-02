# frozen_string_literal: true

require 'open3'
require 'rbconfig'
require 'fileutils'
require 'tmpdir'
require 'circt/graph_interpreter'

DEMO = <<~'RUBY'
  require 'circt/graph_interpreter'
  class Counter < CIRCT::Component
    clocked!
    output :count, uint(8)
    behavior do
      n = reg(:n, uint(8), init: 0)
      n <= n.add_wrap(1)
      count <= n
    end
  end
  counter = Counter.new
  counter.reset.step(cycles: 5)
  library = CIRCT::GraphInterpreter::Library.load.file
  puts "IRB #{counter.backend} count=#{counter.peek(:count)} from #{library}" unless defined?(CIRCT::Compiler)
  counter.close
RUBY

def check_irb(library, *options)
  env = {'PATH' => '', 'IRBRC' => File::NULL, 'CIRCT_GRAPH_LIBRARY' => nil}
  out, err, status = Open3.capture3(env, RbConfig.ruby, *options, '-rirb', '-e', 'IRB.start', stdin_data: DEMO)
  expected = "IRB graph count=5 from #{library}"
  abort "IRB failed\n#{out}#{err}" unless status.success? && out.lines.any? { |line| line.strip == expected }
end

installed = CIRCT::GraphInterpreter::Library.path
check_irb(installed)

# Reuse the tested binary in a private copy of the source layout. A gem
# installation has regular Rust sources instead of the checkout symlink.
Dir.mktmpdir do |root|
  gem = File.join(root, 'gems/circt-graph-interpreter')
  lib = File.join(gem, 'lib')
  link = File.join(gem, 'ext/graph/src')
  built = File.join(root, 'pkg/graph/release', File.basename(installed))
  FileUtils.mkdir_p([File.dirname(link), File.dirname(built)])
  FileUtils.cp_r(File.expand_path('../gems/circt-graph-interpreter/lib', __dir__), lib)
  FileUtils.cp(installed, built)
  paths = %w[support dsl sim-ruby].map { |name| File.expand_path("../gems/circt-#{name}/lib", __dir__) }
  args = ['-I', [lib, *paths].join(File::PATH_SEPARATOR)]
  File.symlink(File.expand_path('../gems/circt-graph-interpreter/ext/graph/src', __dir__), link)
  check_irb(built, *args)
  bundled = File.join(lib, File.basename(installed))
  FileUtils.cp(installed, bundled)
  check_irb(bundled, *args)
  File.unlink(bundled)
  File.unlink(link)
  Dir.mkdir(link)
  system({'CIRCT_GRAPH_LIBRARY' => nil}, RbConfig.ruby, '--disable-gems', *args,
         '-rcirct/graph_interpreter', '-e', <<~'RUBY', exception: true)
    begin
      CIRCT::GraphInterpreter::Library.path
      abort 'Loaded a parent checkout library from an installed gem'
    rescue CIRCT::GraphInterpreter::Error
    end
  RUBY
end
puts 'Verified installed and source-checkout Rust graph interpreters in IRB with PATH empty.'
