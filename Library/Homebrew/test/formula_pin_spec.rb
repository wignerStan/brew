# typed: true
# frozen_string_literal: true

require "formula_pin"

RSpec.describe FormulaPin do
  subject(:formula_pin) { described_class.new(formula) }

  let(:name) { "double" }
  let(:formula) { instance_double(Formula, name:, rack: HOMEBREW_CELLAR/name, possible_names: [name]) }

  before do
    formula.rack.mkpath

    allow(formula).to receive(:installed_prefixes) do
      formula.rack.directory? ? formula.rack.subdirs.sort : []
    end

    allow(formula).to receive(:installed_kegs) do
      formula.installed_prefixes.map { |prefix| Keg.new(prefix) }
    end
  end

  it "is not pinnable by default" do
    expect(formula_pin).not_to be_pinnable
  end

  it "is pinnable if the Keg exists" do
    (formula.rack/"0.1").mkpath
    expect(formula_pin).to be_pinnable
  end

  context "with an installed version" do
    before do
      (formula.rack/"0.1").mkpath
      formula_pin.pin
    end

    it "pins the keg", :aggregate_failures do
      expect(formula_pin).to be_pinned
      expect(HOMEBREW_PINNED_KEGS/name).to be_a_directory
      expect(HOMEBREW_PINNED_KEGS.children.count).to eq(1)
    end

    it "removes the last pin", :aggregate_failures do
      formula_pin.unpin
      expect(formula_pin).not_to be_pinned
      expect(HOMEBREW_PINNED_KEGS).not_to be_a_directory
    end
  end

  context "when the Keg is in the Rack of an alias" do
    let(:alias_name) { "double-alias" }
    let(:alias_keg) { HOMEBREW_CELLAR/alias_name/"0.1" }

    before do
      alias_keg.mkpath
      allow(formula).to receive_messages(possible_names: [name, alias_name], installed_kegs: [Keg.new(alias_keg)])
    end

    it "pins the Keg" do
      formula_pin.pin

      expect(formula_pin.pinned_version).to eq(PkgVersion.parse("0.1"))
    end

    it "finds a pin recorded under the alias" do
      HOMEBREW_PINNED_KEGS.mkpath
      (HOMEBREW_PINNED_KEGS/alias_name).make_relative_symlink(alias_keg)

      expect(formula_pin).to be_pinned
    end
  end

  context "with a dangling pin" do
    before do
      HOMEBREW_PINNED_KEGS.mkpath
      (HOMEBREW_PINNED_KEGS/name).make_relative_symlink(formula.rack/"missing")
    end

    it "recognises a stale pin", :aggregate_failures do
      expect(formula_pin.stale?).to be(true)
      expect(formula_pin).not_to be_pinned
    end

    it "replaces the pin with a live local keg", :aggregate_failures do
      (formula.rack/"0.1").mkpath
      formula_pin.pin
      expect(formula_pin).to be_pinned
      expect(formula_pin.pinned_version.to_s).to eq("0.1")
    end

    it "removes a dangling pin" do
      formula_pin.unpin
      expect(HOMEBREW_PINNED_KEGS/name).not_to be_a_symlink
    end
  end

  context "with an inherited version" do
    let(:inherited_keg) { formula.rack/"0.2" }
    let(:inherited_paths) { [inherited_keg] }

    before do
      inherited_keg.mkpath
      allow(Homebrew::Overlay).to receive_messages(active?: true, base_prefix: HOMEBREW_PREFIX/"base")
      allow(Homebrew::Overlay).to receive(:inherited_keg?) { |path| inherited_paths.include?(Pathname(path)) }
    end

    it "does not pin an inherited-only keg" do
      formula_pin.pin
      expect(formula_pin).not_to be_pinned
    end

    context "with a private version" do
      before { (formula.rack/"0.1").mkpath }

      it "pins the newest user-owned keg instead of a newer inherited keg" do
        formula_pin.pin
        expect(formula_pin.pinned_version.to_s).to eq("0.1")
      end

      it "keeps a private pin stable across base upgrades", :aggregate_failures do
        formula_pin.pin
        expect(formula_pin.pinned_version.to_s).to eq("0.1")
        inherited_paths.replace([(formula.rack/"0.3").tap(&:mkpath)])
        expect(formula_pin).to be_pinned
        expect(formula_pin.pinned_version.to_s).to eq("0.1")
      end
    end

    context "with a pin to the inherited version" do
      before do
        (formula.rack/"0.1").mkpath
        HOMEBREW_PINNED_KEGS.mkpath
        (HOMEBREW_PINNED_KEGS/name).make_relative_symlink(inherited_keg)
      end

      it "replaces a stale inherited pin with a private one", :aggregate_failures do
        expect(formula_pin.stale?).to be(true)
        expect(formula_pin).not_to be_pinned
        formula_pin.pin
        expect(formula_pin).to be_pinned
        expect(formula_pin.pinned_version.to_s).to eq("0.1")
      end
    end
  end
end
