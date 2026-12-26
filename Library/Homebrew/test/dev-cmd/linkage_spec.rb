# typed: strict
# frozen_string_literal: true

require "cmd/shared_examples/args_parse"
require "dev-cmd/linkage"

RSpec.describe Homebrew::DevCmd::Linkage do
  it_behaves_like "parseable arguments"

  it "checks installed Formulae", :aggregate_failures, :integration_test do
    setup_test_formula "testball", tab_attributes: { installed_on_request: true }

    expect { brew "linkage" }.to be_a_success.and not_to_output.to_stdout.and not_to_output.to_stderr
    expect { brew "linkage", "testball" }.to be_a_success.and not_to_output.to_stdout.and not_to_output.to_stderr
  end

  context "with an active overlay" do
    sig { returns(Homebrew::DevCmd::Linkage) }
    subject(:command) { described_class.new(["--test", "testball"]) }

    sig { returns(Keg) }
    let(:keg) { instance_double(Keg, name: "testball") }

    before do
      allow(command.args.named).to receive(:to_default_kegs).and_return([keg])
      allow(Homebrew::Overlay).to receive(:active?).and_return(true)
      allow(CacheStoreDatabase).to receive(:use).with(:linkage).and_yield(CacheStoreDatabase.new(:linkage))
    end

    it "rebuilds cached library paths" do
      checker = instance_double(LinkageChecker, display_test_output: nil, broken_library_linkage?: false)
      expect(LinkageChecker).to receive(:new).with(keg, hash_including(rebuild_cache: true)).and_return(checker)
      command.run
    end
  end

  context "with a dependency without linkage" do
    sig { returns(Formula) }
    let(:test_formula) do
      formula("testball") do
        T.bind(self, T.class_of(Formula))
        url "file://#{TEST_FIXTURE_DIR}/tarballs/testball-0.1.tbz"
        sha256 TESTBALL_SHA256

        depends_on "foo" => :no_linkage
      end
    end

    it "accepts no_linkage dependency tag" do
      expect(test_formula.deps.first).to be_no_linkage
    end
  end
end
