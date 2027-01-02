# frozen_string_literal: true

require 'circt/dsl'
require 'rhdl/hdl'

module CIRCT
  HDL = RHDL::HDL
end
require_relative 'ip/handshake'
require_relative 'ip/storage'
require_relative 'ip/random'
