# frozen_string_literal: true

require_relative '../gems/circt-core/lib/rhdl/codegen/circt/host'

core = RHDL::Codegen::CIRCT::NativeCore
%w[x86_64-linux-gnu x86_64-darwin24 arm64-darwin24 aarch64-darwin24].each do |platform|
  jobs = core.build_jobs(platform)
  raise 'Missing or duplicate binaries' unless jobs.flat_map(&:last).sort == core::FILES.sort
  raise "Unexpected cross build on #{platform}" unless jobs == [[%w[-p circt-capi -p circt-worker], core::FILES]]
end
puts 'Verified native library and isolated worker build targets.'
