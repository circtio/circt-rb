# frozen_string_literal: true

require_relative 'gems/circt-support/lib/circt/version'

module CirctGem
  def self.build(path, summary:, dependencies:, external: {}, native: nil)
    dir = File.dirname(path)
    Gem::Specification.new do |spec|
      spec.name = File.basename(path, '.gemspec')
      spec.version = CIRCT::VERSION
      spec.authors = ['Alex Skryl']
      spec.summary = summary
      spec.homepage = 'https://github.com/circtio/circt-rb'
      spec.license = 'MIT'
      spec.required_ruby_version = '>= 3.1'
      spec.metadata['source_code_uri'] = "#{spec.homepage}/tree/main/gems/#{spec.name}"
      spec.metadata['documentation_uri'] = 'https://github.com/circtio/circt-docs/tree/main/docs'
      spec.metadata['rubygems_mfa_required'] = 'true'
      spec.metadata['allowed_push_host'] = 'https://rubygems.org'
      spec.require_paths = ['lib']
      spec.files = %w[LICENSE README.md] + Dir.glob('lib/**/*.rb', base: dir)
      if spec.name == 'circt-components'
        spec.licenses = %w[MIT Apache-2.0]
        spec.files << 'LICENSE-APACHE-2.0'
      end
      spec.files.concat(Dir.glob('lib/**/*.py', base: dir)) if spec.name == 'circt-import'
      spec.files.concat(native_files(dir, native)) if native
      if File.directory?(File.join(dir, 'exe'))
        spec.bindir = 'exe'
        spec.executables = Dir.children(File.join(dir, 'exe')).sort
        spec.files.concat(spec.executables.map { |file| "exe/#{file}" })
      end
      dependencies.each { |name| spec.add_runtime_dependency name, "= #{spec.version}" }
      external.each { |name, version| spec.add_runtime_dependency name, version }
    end
  end

  # Source checkouts use links to sibling projects. Ship regular source files,
  # never those links, Cargo build trees or prebuilt libraries.
  def self.native_files(dir, family)
    native_dir = 'lib/rhdl/sim/native'
    case family
    when :host
      require_relative 'gems/circt-core/lib/rhdl/codegen/circt/native_sources'
      root = CirctNativeSources::ROOT
      CirctNativeSources.files(File.join(dir, root)).map { |path| File.join(root, path) }
    when :ir, :netlist
      unless File.file?(File.expand_path('../circt-runtime/ruby_sources.rb', __dir__))
        raise ArgumentError, 'Check out circt-runtime beside circt-rb with Git symlinks enabled.'
      end
      require_relative '../circt-runtime/ruby_sources'
      files = CirctRuntime::RubySources.files(File.join(dir, native_dir), family: family)
      files.map { |file| File.join(native_dir, file) }
    else
      raise ArgumentError, "Unknown native component #{family}"
    end
  end
end
