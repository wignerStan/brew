# typed: strict
# frozen_string_literal: true

require "keg"
require "overlay"
require "utils/path"

# Helper functions for pinning a formula.
class FormulaPin
  sig { params(formula: Formula).void }
  def initialize(formula)
    @formula = formula
  end

  sig { returns(Pathname) }
  def path
    @formula.possible_names.map { |name| HOMEBREW_PINNED_KEGS/name }.find(&:symlink?) ||
      (HOMEBREW_PINNED_KEGS/@formula.name)
  end

  sig { void }
  def pin
    unpin if stale?
    installed_kegs = @formula.installed_kegs.reject do |keg|
      Homebrew::Overlay.inherited_keg?(keg.to_path)
    end
    latest_keg = installed_kegs.max_by(&:scheme_and_version)
    return if latest_keg.nil? || pinned?

    (HOMEBREW_PINNED_KEGS/latest_keg.name).make_relative_symlink(latest_keg.rack/latest_keg.version.to_s)
  end

  sig { void }
  def unpin
    path.unlink if path.symlink?
    Utils::Path.rmdir_if_possible(HOMEBREW_PINNED_KEGS)
  end

  sig { params(from_tap: T::Boolean).returns(T::Boolean) }
  def pinned?(from_tap: false)
    pin = path
    return false unless pin.symlink?
    return false unless pin.exist?
    return false if Homebrew::Overlay.inherited_keg?(Utils::Path.resolved_path(pin))

    !from_tap || @formula.installed_prefixes(from_tap:).any? { |prefix| File.identical?(pin, prefix) }
  rescue SystemCallError
    false
  end

  # A dangling pin and a live pin into the administrator Cellar are both stale:
  # neither can provide a durable user-owned version selection.
  sig { returns(T::Boolean) }
  def stale?
    return false unless path.symlink?
    return true unless path.exist?

    Homebrew::Overlay.inherited_keg?(Utils::Path.resolved_path(path))
  rescue SystemCallError
    true
  end

  sig { returns(T::Boolean) }
  def pinnable?
    !@formula.installed_prefixes.empty?
  end

  sig { returns(T.nilable(PkgVersion)) }
  def pinned_version
    Keg.new(Utils::Path.resolved_path(path)).version if pinned?
  end
end
