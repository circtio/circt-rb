# frozen_string_literal: true

require 'digest/sha2'
require 'rhdl/workspace'
require_relative 'native_core'
require_relative 'verifier'

module RHDL
  module Codegen
    module CIRCT
      # The DSL already built all operations. This boundary owns portable
      # source paths, request sizes and no hardware semantics.
      module NativeBuilder
        CONSTRUCTION = 'circt.construction.v2'
        BATCH_SIZE = 32
        BATCH_VALUES = 32_768

        def self.build(payload)
          raise FrontendError, "Expected #{CONSTRUCTION}" unless payload[:format] == CONSTRUCTION

          verify_construction!(NativeCore.request('build', payload))
        rescue ArgumentError => e
          raise FrontendError, e.message
        end

        def self.verify_construction!(result)
          return result if result['construction'] == CONSTRUCTION

          raise FrontendError, "Incompatible circt-host. Rebuild with #{CONSTRUCTION} support."
        end

        class Submission
          attr_reader :sources

          def initialize(graph, roots = {})
            @graph, @roots = graph, roots
            @sources, @paths, @prefixes = {}, {}, {}
            @modules = graph.fetch(:modules)
            @base = graph.slice(:top, :format)
          end

          def compile
            if split?
              fragments
            else
              request(@graph.merge(modules: prepare(@modules)))
            end
          end

          def wrap(native)
            # The imported definitions are already in the native design.
            graph = @graph.merge(modules: prepare([@modules.last]))
            record(NativeBuilder.verify_construction!(native.query('wrap', **graph)))
          end

          private

          # Whole-circuit features need a shared preamble and trailer.
          def split?
            return false if @graph[:layers] || @modules.size == 1
            return false if @modules.size <= BATCH_SIZE && @modules.sum { |m| m[:items].size } <= BATCH_VALUES

            @modules.none? do |mod|
              mod[:domains] || mod[:tests] || !Array(mod[:objects]).empty? ||
                mod[:property_assertions] || mod[:items].any? { |i| i[:op] == :choice }
            end
          end

          def fragments
            @interfaces, @annotations, @latches, @body = {}, [], [], +''
            group, size = [], 0
            @modules.each do |mod|
              group << mod
              size += mod[:items].size
              next if group.size < BATCH_SIZE && size < BATCH_VALUES

              append(group)
              group, size = [], 0
            end
            append(group) unless group.empty?
            names = @modules.map { |mod| mod.fetch(:name) }
            header = NativeBuilder.build(@base.merge(header: {names: names, annotations: @annotations}))
            {'firrtl' => header.fetch('header') << @body, 'latches' => @latches, 'construction' => CONSTRUCTION}
          end

          def append(group)
            dependencies = {}
            group.each do |mod|
              mod[:items].each do |item|
                next unless item[:op] == :instance
                name = item.fetch(:module)
                dependencies[name] = @interfaces[name] if @interfaces.key?(name)
              end
            end
            result = request(@base.merge(fragment: true, modules: prepare(group), dependencies: dependencies.values))
            result.fetch('interfaces').each { |iface| @interfaces[iface.fetch('name')] = iface }
            @annotations.concat(result.fetch('annotations'))
            @latches.concat(result.fetch('latches'))
            @body << "\n" unless @body.empty?
            @body << result.fetch('body')
          end

          def request(payload)
            record(NativeBuilder.build(payload))
          end

          def record(result)
            result.fetch('files').each do |file|
              next if @sources.key?(file)
              path = @paths.fetch(file, file)
              @sources[file] = Digest::SHA256.file(path).hexdigest if File.file?(path)
            end
            result
          end

          def prepare(group)
            group.map do |mod|
              root = @roots[mod.fetch(:name)]
              @files = @prefixes[root] ||= {}
              @dirs = RHDL::Workspace.source_prefixes(root)
              located(mod).merge(items: mod[:items].map { |item| located(item) }, body: statements(mod[:body]))
            end
          end

          def statements(body)
            body.map do |stmt|
              copy = located(stmt)
              case stmt[:op]
              when :when then copy.merge(then: statements(stmt[:then]), otherwise: statements(stmt[:otherwise]))
              when :layer then copy.merge(body: statements(stmt[:body]))
              else copy
              end
            end
          end

          # Keep original locations on the definition for the debugger and
          # diagnostics. Rewrite only the batch on its way to the native core.
          def located(item)
            path, line = item[:loc]
            return item unless path
            file = @files[path] ||= begin
              prefix = @dirs.find { |dir| path.start_with?(dir) }
              short = prefix ? path.delete_prefix(prefix) : File.basename(path)
              @paths[short] ||= path
              short
            end
            return item if file == path
            item.merge(loc: [file, line])
          end
        end
      end
    end
  end
end
