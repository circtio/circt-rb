# frozen_string_literal: true

require 'circt/sim/ruby'
require_relative 'graph_interpreter/library'
require_relative 'graph_interpreter/session'
require_relative 'graph_interpreter/frame'

module CIRCT
  # Interpret an elaborated generator or a portable construction graph in
  # process. The compiler, simulator plans and CIRCT tools are never needed.
  module GraphInterpreter
    class Error < Typed::Error; end

    def self.open(source, parameters: {}, choices: {}, layers: nil, registers: {}, memories: {}, monitors: nil)
      if source.is_a?(Class) && source <= Component
        source = source.elaborate(choices: choices, layers: layers, **parameters)
      elsif !parameters.empty? || !choices.empty? || layers
        raise ArgumentError, 'Only a component class accepts elaboration options'
      end
      request = {op: 'open', registers: {}, memories: {}}
      if source.is_a?(Typed::Definition)
        source.require_simulation!(:graph)
        request[:graph] = source.native_graph(monitors: monitors)
        defaults(source, request)
      elsif source.is_a?(Hash)
        request[:graph] = source
      else
        raise ArgumentError, 'Expected a CIRCT component class, definition or construction graph'
      end
      request[:registers].merge!(Session.inputs(registers))
      request[:memories].merge!(Session.inputs(memories))
      session = Session.new(Library.load, request)
      return session unless block_given?

      begin
        yield session
      ensure
        session.close
      end
    end

    # Power-on defaults for class declarations are simulator state. Do not
    # insert presets or zero-initialized RAMs into the portable hardware.
    def self.defaults(definition, request, prefix = '')
      definition.state_registers.each do |name, reg|
        item = definition.items.fetch(reg.id)
        next if item[:preset]
        initial = definition.state_defaults[name]
        reg.type.each_leaf do |path, _, _|
          key = prefix + [item[:name], *path].join('.')
          request[:registers][key] = initial.nil? ? '0' : path.reduce(initial, :[]).to_s
        end
      end
      definition.storage_ids.each_value do |id|
        item = definition.items.fetch(id)
        request[:memories][prefix + item.fetch(:name).to_s] = '0' unless item[:initial]
      end
      definition.children.each do |id, child|
        defaults(child, request, "#{prefix}#{definition.items[id][:name]}.")
      end
    end
    private_class_method :defaults
  end
end
