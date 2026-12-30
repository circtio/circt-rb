# frozen_string_literal: true

module RHDL
  # Installed gems use the caller's directory for project inputs and outputs.
  # A development checkout also supports invocations outside the repository.
  module Workspace
    def self.root
      File.expand_path(ENV.fetch('CIRCT_WORKSPACE_ROOT') { checkout || Dir.pwd })
    end

    # Ruby's require can report a physical filename even when the project
    # was opened through a link. Keep both spellings for source maps and
    # resolve only the local workspace, never a filename from input IR.
    def self.source_prefixes(package = nil)
      dir = root
      roots = [package, dir]
      roots << File.realpath(dir) if File.directory?(dir)
      roots.compact.uniq.map { |path| File.join(path, '') }
    end

    def self.checkout
      dir = __dir__
      until File.dirname(dir) == dir
        return dir if File.file?(File.join(dir, 'lib/rhdl.rb')) &&
                      File.directory?(File.join(dir, 'packages/circt-rb')) &&
                      File.directory?(File.join(dir, 'examples'))

        dir = File.dirname(dir)
      end
    end
  end
end
