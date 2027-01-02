# frozen_string_literal: true

require 'open3'
require 'rbconfig'

# Exercise real installed gems in IRB. The source checkout, Cargo and
# CIRCT tools must not participate in elaboration or a clock step.
demo = <<~'RUBY'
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
  puts "IRB #{counter.backend} count=#{counter.peek(:count)}" unless defined?(CIRCT::Compiler)
  counter.close
RUBY
env = {'PATH' => '', 'IRBRC' => File::NULL, 'CIRCT_GRAPH_LIBRARY' => nil}
out, err, status = Open3.capture3(env, RbConfig.ruby, '-rirb', '-e', 'IRB.start', stdin_data: demo)
abort "IRB failed\n#{out}#{err}" unless status.success? && out.lines.any? { |line| line.strip == 'IRB graph count=5' }
puts 'Verified the installed Rust graph interpreter in IRB with PATH empty.'
