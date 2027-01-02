# frozen_string_literal: true

require 'circt/version'

module RHDL
  module Sim
  end

  def self.minimal_runtime?
    ENV['RHDL_MINIMAL_RUNTIME'] == '1'
  end
end

module CIRCT
  Sim = RHDL::Sim
end
