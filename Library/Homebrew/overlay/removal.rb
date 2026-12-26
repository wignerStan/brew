# typed: strict
# frozen_string_literal: true

module Homebrew
  module Overlay
    # A forced uninstall can remove local versions from a mixed rack. Keep
    # inherited-only requests for reporting after the private removals finish.
    sig {
      params(kegs_by_rack: T::Hash[Pathname, T::Array[Keg]], force: T::Boolean)
        .returns([T::Hash[Pathname, T::Array[Keg]], T::Array[InheritedKegError]])
    }
    def self.partition_uninstall_kegs(kegs_by_rack, force:)
      return [kegs_by_rack, []] unless active?

      errors = T.let([], T::Array[InheritedKegError])
      if force
        local_kegs_by_rack = T.let({}, T::Hash[Pathname, T::Array[Keg]])
        kegs_by_rack.each do |rack, kegs|
          local_kegs = kegs.reject { |keg| inherited_keg?(keg.to_path) }
          if local_kegs.empty?
            next if kegs.empty?

            errors << InheritedKegError.new(Pathname(kegs.fetch(0).to_path), base_prefix)
          else
            local_kegs_by_rack[rack] = local_kegs
          end
        end
        kegs_by_rack = local_kegs_by_rack
      elsif (inherited_keg = kegs_by_rack.values.flatten.find { |keg| inherited_keg?(keg.to_path) })
        raise InheritedKegError.new(Pathname(inherited_keg.to_path), base_prefix)
      end

      [kegs_by_rack, errors]
    end
  end
end
