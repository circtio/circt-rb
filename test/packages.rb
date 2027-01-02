# frozen_string_literal: true

# Run with plain Ruby from either Ruby repository after bundle install. Resolve
# the local graph with Bundler, then exercise RubyGems with no source load paths.
require 'bundler'
require 'tmpdir'
require_relative 'consumer'

sdk = File.expand_path('..', __dir__)
root = Bundler.root.to_s
system(PackageConsumer::CLEAN_ENV, RbConfig.ruby, File.join(__dir__, 'reference_shell.rb'), exception: true) if root == sdk
tests = root == sdk ? %w[entrypoints.rb cli_installed.rb single_elaboration.rb storage.rb vector_ports.rb] : %w[installed.rb]
if root == sdk
  require_relative 'typed_suite'
  TypedSuite.verify!
  tests.concat(TypedSuite::PORTABLE.map { |name| "typed/#{name}.rb" })
end
projects = [sdk, root].uniq
packages, external = Bundler.load.specs.partition { |spec| spec.name.match?(/\Acirct(?:-|$)/) }
expected = projects.flat_map { |project| Dir[File.join(project, 'gems/*/*.gemspec')] }
abort 'Gemfile must resolve every local gem' unless packages.map(&:loaded_from).sort == expected.sort

PackageConsumer.with_home(external.reject { |spec| spec.name == 'bundler' }) do |home, env|
  # Bundler provides specifications in dependency order. Install only the
  # strict builds so omissions in the payload fail outside the checkout.
  packages.each do |spec|
    PackageConsumer.install(spec, home)
  end

  Dir.mktmpdir('circt-consumer') do |dir|
    tests.each do |test|
      runtime = test.start_with?('typed/') ? env.merge('RHDL_MINIMAL_RUNTIME' => '1', 'BACKENDS' => nil, 'PATH' => '') : env
      system(runtime, RbConfig.ruby, File.join(root, 'test', test), chdir: dir, exception: true)
    end
  end
end
