# typed: strict
# frozen_string_literal: true

require "cmd/overlay-sync"
require "formula"
require "missing"
require "cmd/shared_examples/args_parse"

RSpec.describe Homebrew::Cmd::OverlaySync do
  it_behaves_like "parseable arguments"

  it "forces an active overlay reconciliation" do
    allow(Homebrew::Overlay).to receive(:active?).and_return(true)
    expect(Homebrew::Overlay).to receive(:sync!).once

    described_class.new([]).run
  end

  context "with --repair" do
    sig { returns(Homebrew::Cmd::OverlaySync) }
    subject(:command) { described_class.new(["--repair"]) }

    sig { returns(Formula) }
    let(:local_formula) { instance_double(Formula, name: "local") }

    before do
      inherited = instance_double(Formula, name: "inherited")
      allow(Homebrew::Overlay).to receive(:active?).and_return(true)
      allow(Formula).to receive(:installed).and_return([local_formula, inherited])
      allow(Homebrew::Overlay).to receive(:local_realizations?).with("local").and_return(true)
      allow(Homebrew::Overlay).to receive(:local_realizations?).with("inherited").and_return(false)
      allow(Homebrew::Missing).to receive(:deps).with([local_formula]).and_return({})
    end

    sig { void }
    def run_repair
      expect(Homebrew::Overlay).to receive(:sync!).twice
      command.run
    end

    sig { params(args: String, success: T::Boolean).void }
    def expect_brew(*args, success: true)
      expect(command).to receive(:system).with(HOMEBREW_BREW_FILE.to_s, *args).ordered.and_return(success)
    end

    it "repairs only missing dependencies of local formulae", :aggregate_failures do
      allow(Homebrew::Missing).to receive(:deps).with([local_formula]).and_return({ "local" => ["dependency"] })
      expect_brew "install", "--formula", "dependency"
      expect_brew "missing", "local"
      expect_brew "linkage", "--test", "local"
      run_repair
    end

    it "rebuilds only local formulae with broken linkage", :aggregate_failures do
      expect_brew "missing", "local"
      expect_brew "linkage", "--test", "local", success: false
      expect_brew "reinstall", "--formula", "local"
      expect_brew "linkage", "--test", "local"
      run_repair
    end
  end

  it "rejects use outside an active overlay", :aggregate_failures, :integration_test do
    allow(Homebrew::Overlay).to receive(:active?).and_return(false)
    expect(Homebrew::Overlay).not_to receive(:sync!)

    expect { described_class.new([]).run }
      .to output(/requires an active per-user Homebrew overlay/).to_stderr
    expect(Homebrew).to have_failed
  end
end
