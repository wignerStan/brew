# typed: true
# frozen_string_literal: true

require "overlay"

RSpec.describe Homebrew::Overlay::ReinstallBackup do
  let(:root) { mktmpdir }
  let(:prefix) { root/"user" }
  let(:base_prefix) { root/"base" }
  let(:keg_path) { cellar/"foo/2.0" }
  let(:backup) { described_class.new(keg_path).start! }

  def cellar = prefix/"Cellar"

  before do
    (keg_path/"bin").mkpath
    (keg_path/"bin/foo").write("old\n")
    (base_prefix/"Cellar").mkpath
    stub_const("HOMEBREW_PREFIX", prefix)
    stub_const("HOMEBREW_CELLAR", cellar)
    allow(Homebrew::EnvConfig).to receive_messages(
      overlay?:            true,
      overlay_active?:     true,
      overlay_base_prefix: base_prefix.to_s,
    )
    allow(Homebrew::Overlay).to receive_messages(
      mutation_active?: true,
      sync!:            nil,
    )
    Homebrew::Overlay.clear_caches!
    backup
    install_replacement
  end

  def install_replacement
    (keg_path/"bin").mkpath
    (keg_path/"bin/foo").write("new\n")
    Homebrew::Overlay.record_base_generation!(keg_path, "a" * 64)
  end

  it "does not treat a package-local generation marker as commit authority", :aggregate_failures do
    expect(backup.committed_replacement?).to be(false)
    backup.restore!
    expect((keg_path/"bin/foo").read).to eq("old\n")
  end

  context "with a journal-committed replacement" do
    before { Homebrew::Overlay.mark_reinstall_committed!("foo", "2.0", keg_path) }

    def control = cellar/".homebrew-overlay-failed"/backup.id

    it "keeps the exact replacement after its descriptive marker is removed", :aggregate_failures do
      expect((control/"state").read).to eq("committed\n")
      (keg_path/Homebrew::Overlay::BASE_GENERATION_MARKER).unlink
      expect(backup.committed_replacement?).to be(true)
      backup.discard!
      expect(control).not_to exist
    end

    context "when the replacement identity changes" do
      def original = cellar/"foo/2.0-original"

      before do
        keg_path.rename(original)
        install_replacement
      end

      after do
        FileUtils.rm_rf(keg_path)
        original.rename(keg_path) if original.exist?
        backup.discard!
      end

      it "refuses rollback" do
        expect { backup.committed_replacement? }
          .to raise_error(Homebrew::Overlay::TransactionFailure, /replacement changed/)
      end
    end
  end
end
