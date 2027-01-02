# frozen_string_literal: true

require_relative '../../gem_spec'

CirctGem.build(__FILE__,
               summary: 'Ruby hardware declarations and elaboration for CIRCT',
               dependencies: %w[circt-support])
