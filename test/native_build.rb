# frozen_string_literal: true

require_relative '../gems/circt-core/lib/rhdl/codegen/circt/host'

core = RHDL::Codegen::CIRCT::NativeCore
# The shared macOS release is Intel-only. Ruby and its in-process library
# should keep their own architecture even when the workers run via Rosetta.
%w[x86_64-linux-gnu x86_64-darwin24 arm64-darwin24 aarch64-darwin24].each do |platform|
  jobs = core.build_jobs(platform)
  raise 'Missing or duplicate binaries' unless jobs.flat_map(&:last).sort == core::FILES.sort
  if platform.start_with?('arm64', 'aarch64')
    library, workers = jobs
    raise 'Foreign architecture library' unless library == [%w[-p circt-capi], [core::LIBRARY]]
    raise 'Wrong worker target' unless workers.first == %w[-p circt-worker --target x86_64-apple-darwin]
  else
    raise 'Unexpected cross build' unless jobs == [[%w[-p circt-capi -p circt-worker], core::FILES]]
  end
end
puts 'Verified native library and isolated worker build targets.'
