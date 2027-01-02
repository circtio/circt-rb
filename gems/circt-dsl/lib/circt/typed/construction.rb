# frozen_string_literal: true

module CIRCT
  module Typed
    class Definition
      def native_graph(monitors: nil)
        modules, layers, visited, next_suffix = [], {}, {}, {name => 0}
        insert = lambda do |mod|
          next visited.fetch(mod) if visited.key?(mod)
          if mod.klass.simulation_only?
            callback = mod.klass.simulation_callback
            raise Unsupported, "#{mod.name} has a simulation-only #{callback.name} callback at #{callback.source_location.join(':')}"
          end
          items = mod.items.dup
          descendants = {}
          mod.children.each do |id, child|
            child_name, monitors_for_child = insert.call(child)
            items[id] = items[id].merge(module: child_name)
            descendants[id] = monitors_for_child
          end
          unless monitors
            mod.variants.each do |id, (option, alternatives)|
              mapping = alternatives.transform_values { |variant| insert.call(variant).first }
              items[id] = items[id].merge(op: :choice, option: option, choices: mapping)
            end
          end
          mod.layers.each do |path, style|
            raise Error, "Conflicting layer declarations for #{path}" if layers.key?(path) && layers[path] != style
            layers[path] = style
          end
          body = mod.body.dup
          observed = []
          if monitors
            observed = mod.observe_checks(items, body, descendants)
          else
            body.concat(mod.check_statements)
          end
          data = mod.module_options.merge(items: items, body: body, loc: mod.loc)
          data.delete(:tests) if monitors
          module_name = mod.name
          if !mod.equal?(self) && next_suffix.key?(module_name)
            begin
              suffix = next_suffix[mod.name] += 1
              module_name = "#{mod.name}_#{suffix}"
            end while next_suffix.key?(module_name)
          end
          next_suffix[module_name] = 0
          modules << data.merge(name: module_name)
          visited[mod] = [module_name, observed]
        end
        _, observations = insert.call(self)
        monitors&.concat(observations)
        graph = { format: 'circt.construction.v2', top: name, modules: modules }
        graph[:layers] = layers.map { |path, style| {name: path, style: style} } unless layers.empty?
        graph
      end
    end
  end
end
