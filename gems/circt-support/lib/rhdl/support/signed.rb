# frozen_string_literal: true

module RHDL
  module DSL
    # Operation names shared by the runtime projection and Ruby raiser.
    module Signed
      PREDICATES = { slt: :<, sle: :<=, sgt: :>, sge: :>= }.freeze
      METHODS = { shrs: :'>>>', divs: :divs, mods: :mods, slt: :slt, sle: :sle, sgt: :sgt, sge: :sge }.freeze
      OPS = METHODS.values.freeze
    end
  end
end
