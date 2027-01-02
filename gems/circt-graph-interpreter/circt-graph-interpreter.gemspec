# frozen_string_literal: true

require_relative '../../gem_spec'

spec = CirctGem.build(__FILE__,
                      summary: 'Interactive Rust simulation of CIRCT hardware graphs in Ruby',
                      dependencies: %w[circt-sim-ruby],
                      external: {'fiddle' => '~> 1.1.1'})
sources = Dir.glob('ext/graph/src/**/*.rs', base: __dir__).sort
unless sources.include?('ext/graph/src/lib.rs') && sources.include?('ext/graph/src/ffi.rs')
  raise ArgumentError, 'Check out circt-runtime beside circt-rb with Git symlinks enabled.'
end
spec.extensions = ['ext/graph/extconf.rb']
spec.files += %w[ext/graph/Cargo.toml ext/graph/Cargo.lock] + sources + spec.extensions
spec
