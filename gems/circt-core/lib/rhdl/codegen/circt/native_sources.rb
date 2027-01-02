# frozen_string_literal: true

# The gemspec and source installer use exactly the same locked workspace.
# Walk only crate inputs. Exclude target trees, tests, caches and developer files.
module CirctNativeSources
  class IncompleteCheckout < ArgumentError; end

  CRATES = %w[backends builder capi core import mlir projection raise sys worker].freeze
  ROOT = 'lib/rhdl/codegen/circt/native'
  module_function

  def files(root)
    inputs = %w[Cargo.lock Cargo.toml LICENSE include/circtio.h crates/circt-sys/wrapper.h
                crates/circt-sys/build.rs crates/circt-import/python/slang.py]
    CRATES.each do |name|
      path = "crates/circt-#{name}"
      inputs << "#{path}/Cargo.toml"
      inputs << "#{path}/src/lib.rs" unless name == 'worker'
      inputs.concat Dir.glob("#{path}/src/**/*.{rs,h,inc,txt,cpp,in}", base: root)
      inputs.concat Dir.glob("#{path}/build.rs", base: root)
    end
    inputs.uniq.sort.map do |file|
      source = File.join(root, file)
      unless File.file?(source) && !File.symlink?(source)
        raise IncompleteCheckout, "Missing #{file}. Check out circt-host beside circt-rb with Git symlinks enabled."
      end
      file
    end
  end
end
