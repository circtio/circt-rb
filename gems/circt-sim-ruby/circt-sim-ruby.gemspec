# frozen_string_literal: true

require_relative '../../gem_spec'

CirctGem.build(__FILE__,
               summary: 'Pure Ruby reference simulator for CIRCT hardware generators',
               dependencies: %w[circt-dsl])
