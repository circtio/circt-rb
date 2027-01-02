# frozen_string_literal: true

# Cargo resolves workspace inheritance and removes unrelated dependencies
# from the package lock. Keep only the standalone crate metadata in the SDK.
# The gemspec takes actual Rust sources from the sibling runtime checkout.
require 'rubygems/package'
require 'tmpdir'
require 'zlib'

runtime = File.expand_path('../../circt-runtime', __dir__)
dest = File.expand_path('../gems/circt-graph-interpreter/ext/graph', __dir__)
write = ARGV.delete('--write')
abort 'Usage: ruby tools/graph_manifest.rb [--write]' unless ARGV.empty?
Dir.mktmpdir('circt-cargo') do |temporary|
  system('cargo', 'package', '--locked', '--allow-dirty', '--no-verify', '--target-dir', temporary,
         '-p', 'circt-graph-interpreter', chdir: runtime, exception: true)
  archive = Dir[File.join(temporary, 'package', '*.crate')].fetch(0)
  expected = %w[Cargo.toml Cargo.lock]
  Zlib::GzipReader.open(archive) do |gz|
    Gem::Package::TarReader.new(gz).each do |entry|
      name = File.basename(entry.full_name)
      next unless expected.delete(name)
      file = File.join(dest, name)
      content = entry.read
      if name == 'Cargo.toml'
        # An installed library does not include Cargo integration tests.
        content = content.gsub(/^\[\[test\]\]\n(?:[^\[].*\n)*?\n/, '')
      end
      File.binwrite(file, content) if write
      abort "Outdated #{name}. Run ruby tools/graph_manifest.rb --write" unless File.binread(file) == content
    end
  end
  abort "Missing package metadata: #{expected.join(', ')}" unless expected.empty?
end
