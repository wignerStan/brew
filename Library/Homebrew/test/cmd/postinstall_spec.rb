# typed: strict
# frozen_string_literal: true

require "cmd/postinstall"
require "cmd/shared_examples/args_parse"

RSpec.describe Homebrew::Cmd::Postinstall do
  sig { returns(Formula) }
  let(:test_formula) do
    instance_double(Formula, prefix: HOMEBREW_CELLAR/"foo/1.0", install_etc_var: nil,
                             post_install_steps_defined?: true, post_install_defined?: false, to_s: "foo")
  end

  it_behaves_like "parseable arguments"

  it "runs a Formula's post-install steps", :aggregate_failures, :integration_test do
    setup_test_formula "testball", <<~RUBY, tab_attributes: { installed_on_request: true }
      def post_install
        (prefix/"postinstall-ran").write "yes"
      end
    RUBY

    expect { brew "postinstall", "testball", "HOMEBREW_TEST_GENERIC_OS" => "1" }
      .to output(/Postinstalling testball/).to_stdout
      .and output(/Sandbox unavailable: running post-install without sandboxing\./).to_stderr.and be_a_success
    expect(Formula["testball"].prefix/"postinstall-ran").to be_a_file
  end

  context "with post-install steps" do
    sig { returns(Homebrew::Cmd::Postinstall) }
    subject(:cmd) { described_class.new(["foo"]) }

    sig { returns(FormulaInstaller) }
    let(:installer) { instance_double(FormulaInstaller) }

    before do
      allow(cmd.args.named).to receive(:to_resolved_formulae).and_return([test_formula])
      allow(FormulaInstaller).to receive(:new).and_return(installer)
    end

    it "rejects inherited formulae before running post-install code", :aggregate_failures do
      allow(Homebrew::Overlay).to receive(:inherited_keg?).with(test_formula.prefix).and_return(true)
      allow(Homebrew::Overlay).to receive(:base_prefix).and_return(HOMEBREW_PREFIX/"base")
      expect(test_formula).not_to receive(:install_etc_var)
      expect { cmd.run }.to raise_error(Homebrew::Overlay::InheritedKegError)
    end

    it "publishes the generation only after the install steps", :aggregate_failures do
      expect(Homebrew::Overlay).to receive(:begin_mutation!).ordered
      expect(test_formula).to receive(:install_etc_var).ordered
      expect(installer).to receive(:post_install).ordered
      expect(Homebrew::Overlay).to receive(:bump_generation!).ordered
      cmd.run
    end

    it "runs them through `FormulaInstaller`", :aggregate_failures do
      options = { debug: false, quiet: false, verbose: false }
      expect(test_formula).not_to receive(:run_post_install_steps)
      expect(FormulaInstaller).to receive(:new).with(test_formula, **options).ordered.and_return(installer)
      expect(installer).to receive(:post_install).ordered
      cmd.run
    end
  end
end
