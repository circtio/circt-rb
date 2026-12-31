# frozen_string_literal: true

# Package a local, same-platform build. This script never uploads artifacts.
require 'digest/sha2'
require 'fileutils'
require 'json'
require 'open3'
require 'rubygems/package'
require 'tmpdir'
require_relative '../gems/circt-core/lib/rhdl/codegen/circt/host'

abort 'Usage: ruby tools/package_core.rb ABSOLUTE_BIN_DIR OUTPUT_DIR' unless ARGV.size == 2
bin, destination = ARGV.map { |arg| File.expand_path(arg) }
source = File.expand_path('../gems/circt-core', __dir__)
api = RHDL::Codegen::CIRCT::NativeCore
ENV['CIRCT_HOST_BIN'] = bin
abort 'Unexpected worker root' unless api.bin_dir == bin
api.library # Check ABI, request protocol, pinned release and compiled features.
key = RUBY_PLATFORM.include?('darwin') ? 'DYLD_LIBRARY_PATH' : 'LD_LIBRARY_PATH'
lib = File.join(RHDL::Codegen::CIRCT::Host.prefix, 'lib')
paths = [lib, *ENV.fetch(key, '').split(File::PATH_SEPARATOR)].reject(&:empty?).uniq
worker_env = { key => paths.join(File::PATH_SEPARATOR) }
api::FILES.drop(1).each do |worker|
  out, status = Open3.capture2e(worker_env, File.join(bin, worker), '--circtio-protocol')
  abort "Incompatible #{worker} in #{bin} (#{out.strip})" unless status.success? && out.strip == "#{worker} #{api::PROTOCOL}"
end

spec = Gem::Specification.load(File.join(source, 'circt-core.gemspec'))
spec.platform = Gem::Platform.local
spec.files = spec.files.reject { |path| path.start_with?("#{CirctNativeSources::ROOT}/") }
FileUtils.mkdir_p(destination)
Dir.mktmpdir('circt-core-platform') do |dir|
  spec.files.each do |path|
    output = File.join(dir, path)
    FileUtils.mkdir_p(File.dirname(output))
    FileUtils.install(File.join(source, path), output, mode: 0o644)
  end

  root = 'lib/circt/native'
  FileUtils.mkdir_p(File.join(dir, root))
  digests = {}
  api::FILES.each do |name|
    path = File.join(root, name)
    spec.files << path
    file = File.join(dir, path)
    FileUtils.install(File.join(bin, name), file, mode: 0o755)
    digests[name] = Digest::SHA256.file(file).hexdigest
  end
  header = File.join(root, 'circtio.h')
  FileUtils.install(File.join(api::ROOT, 'include', 'circtio.h'), File.join(dir, header), mode: 0o644)
  digests['circtio.h'] = Digest::SHA256.file(File.join(dir, header)).hexdigest
  manifest = File.join(root, 'manifest.json')
  payload = { abi: api::ABI, protocol: api::PROTOCOL, platform: spec.platform.to_s, release: api.call('version', ''), files: digests }
  File.write(File.join(dir, manifest), JSON.pretty_generate(payload) + "\n")
  File.chmod(0o644, File.join(dir, manifest))
  spec.files += [manifest, header]
  output = File.join(destination, spec.file_name)
  Dir.chdir(dir) { Gem::Package.build(spec, false, true, output) }
  puts output
end
