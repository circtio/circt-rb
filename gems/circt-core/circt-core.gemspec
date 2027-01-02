# frozen_string_literal: true

require_relative '../../gem_spec'

CirctGem.build(__FILE__,
               summary: 'CIRCT MLIR compiler, typed host and verified hardware designs',
               dependencies: %w[circt-support],
               external: { 'tsort' => '~> 0.1', 'fiddle' => '~> 1.1.1' },
               native: :host)
