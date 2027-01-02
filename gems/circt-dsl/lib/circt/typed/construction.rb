# frozen_string_literal: true

module CIRCT
  module Typed
    class Definition
      # Emit each specialization once, after all of its children. Live memory
      # snapshots distinguish two instances only where their contents differ.
      # Neither traversal nor serialization executes a generator block.
      def native_graph(monitors: nil, top_name: nil, snapshot: nil, &record)
        root = (top_name || name).to_s
        modules, layers, built, suffixes = [], {}, {}, {root => 0}
        stack = [[self, snapshot, nil]]
        until stack.empty?
          mod, state, deps = stack.pop
          key = [mod, state]
          next if built.key?(key)
          unless deps
            unless mod.callbacks.empty?
              raise Unsupported, mod.items.fetch(mod.callbacks.each_key.first).fetch(:message)
            end
            if mod.klass.simulation_only?
              callback = mod.klass.simulation_callback
              raise Unsupported, "#{mod.name} has a simulation-only #{callback.name} callback at #{callback.source_location.join(':')}"
            end
            deps = mod.children.to_h { |id, child| [id, [child, state&.dig(:children, id)]] }
            stack << [mod, state, deps]
            unless monitors
              mod.variants.reverse_each do |_, (_, options)|
                options.reverse_each { |_, variant| stack << [variant, nil, nil] }
              end
            end
            deps.reverse_each { |_, (child, image)| stack << [child, image, nil] }
            next
          end

          items = mod.items.dup
          state&.fetch(:memories)&.each { |id, words| items[id] = items[id].merge(initial: words) }
          descendants = {}
          deps.each do |id, dep|
            child_name, descendants[id] = built.fetch(dep)
            items[id] = items[id].merge(module: child_name)
          end
          unless monitors
            mod.variants.each do |id, (option, alternatives)|
              mapping = alternatives.transform_values { |variant| built.fetch([variant, nil]).first }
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
          unless data[:external] || mod.params.empty?
            bindings = mod.params.filter_map do |param, value|
              value = 1 if value.equal?(true)
              value = 0 if value.equal?(false)
              {kind: :parameter, name: param, value: value.to_s} if value.is_a?(Integer)
            end
            data[:annotations] = data[:annotations] + bindings unless bindings.empty?
          end
          data.delete(:tests) if monitors
          module_name = mod.equal?(self) ? root : mod.name
          if !mod.equal?(self) && suffixes.key?(module_name)
            begin
              suffix = suffixes[mod.name] += 1
              module_name = "#{mod.name}_#{suffix}"
            end while suffixes.key?(module_name)
          end
          suffixes[module_name] = 0
          record&.call(module_name, mod)
          modules << data.merge(name: module_name)
          built[key] = [module_name, observed]
        end
        monitors&.concat(built.fetch([self, snapshot]).last)
        graph = {format: 'circt.construction.v2', top: root, modules: modules}
        graph[:layers] = layers.map { |path, style| {name: path, style: style} } unless layers.empty?
        graph
      end
    end
  end
end
