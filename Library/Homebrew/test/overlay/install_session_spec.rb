# typed: true
# frozen_string_literal: true

require "formula"
require "keg"
require "overlay"
require "sandbox"

RSpec.describe Homebrew::Overlay::InstallSession do
  subject(:session) { described_class.new }

  let(:lease) { instance_double(File) }
  let(:formula) do
    instance_double(
      Formula,
      name:        "foo",
      full_name:   "foo",
      pkg_version: PkgVersion.parse("2.0"),
    )
  end
  let(:keg) { instance_double(Keg, to_path: "/tmp/Cellar/foo/2.0") }

  def generation = "a" * 64

  before do
    allow(Homebrew::Overlay).to receive_messages(
      active?:                     false,
      local_keg_realization?:      false,
      mark_reinstall_committed!:   nil,
      mutation_active?:            false,
      release_base_mutation_lease: nil,
    )
    allow(Homebrew::EnvConfig).to receive(:overlay?).and_return(false)
    allow(Homebrew).to receive_messages(
      failed?:   false,
      "failed=": nil,
    )
  end

  context "with a private prefix" do
    before do
      allow(Homebrew::Overlay).to receive_messages(
        active?:                     true,
        acquire_base_mutation_lease: lease,
        current_base_generation:     generation,
        begin_formula_transaction:   nil,
        mutation_active?:            true,
      )
    end

    def transaction_dir = Pathname("/tmp/overlay/transactions/123")

    def begin_transaction
      transaction = instance_double(
        Homebrew::Overlay::FormulaTransaction,
        id:              "123",
        transaction_dir: transaction_dir,
        finished?:       false,
      )
      expect(Homebrew::Overlay).to receive(:begin_formula_transaction)
        .with(formula, base_generation: generation)
        .and_return(transaction)
      session.start!(formula)
      transaction
    end

    def expect_lease_release
      expect(Homebrew::Overlay).to receive(:release_base_mutation_lease).with(lease).ordered
    end

    it "exposes the current formula transaction to the build sandbox", :aggregate_failures do
      begin_transaction
      sandbox = instance_double(Sandbox)
      expect(session.build_environment).to eq("HOMEBREW_OVERLAY_INSTALL_TRANSACTION_ID" => "123")
      expect(sandbox).to receive(:allow_read_if_exists).with(path: transaction_dir)
      session.apply_build_sandbox_rules(sandbox)
    end

    it "rolls back the transaction and releases its lease", :aggregate_failures do
      transaction = begin_transaction
      expect(session.managed?).to be(true)
      expect(transaction).to receive(:rollback!).ordered
      expect_lease_release
      abort_and_close
    end

    def abort_and_close
      session.abort!
    ensure
      session.close!
    end

    def expect_rollback_failure
      allow(Homebrew).to receive(:failed?).and_return(true, false)
      expect(Homebrew).to receive(:failed=).with(false).ordered
      transaction = begin_transaction
      expect(transaction).to receive(:rollback!).ordered.and_raise(Homebrew::Overlay::TransactionFailure,
                                                                   "rollback failed")
      expect(Homebrew).to receive(:failed=).with(true).ordered
      expect_lease_release
    end

    it "closes the failure scope and lease after rollback errors" do
      expect_rollback_failure
      expect { abort_and_close }.to raise_error(Homebrew::Overlay::TransactionFailure, "rollback failed")
    end

    context "when installing a local keg" do
      before do
        allow(Homebrew::EnvConfig).to receive(:overlay?).and_return(true)
        allow(Homebrew::Overlay).to receive(:mutation_active?).and_return(false, true)
        allow(Homebrew::Overlay).to receive_messages(begin_mutation!: nil, verify_base_generation!: nil)
      end

      def start_local_install
        expect(Homebrew::Overlay).to receive(:validate_local_install_target!).with("foo", "2.0")
        expect(Homebrew::Overlay).to receive(:begin_mutation!)
        session.start!(formula)
      end

      def commit_local_install
        expect(Homebrew::Overlay).to receive(:verify_base_generation!).with(generation).twice.ordered
        expect(Homebrew::Overlay).to receive(:record_base_generation!).with(keg.to_path, generation).ordered
        expect(Homebrew::Overlay).to receive(:verify_base_generation!).with(generation).ordered
        expect(Homebrew::Overlay).to receive(:mark_reinstall_committed!)
          .with("foo", "2.0", Pathname(keg.to_path))
          .ordered
        expect(Homebrew::Overlay).to receive(:bump_generation!).ordered
        session.commit!(keg)
      end

      it "commits a local realization through one durable boundary", :aggregate_failures do
        start_local_install
        commit_local_install
        expect(Homebrew::Overlay).not_to receive(:discard_local_keg!)
        expect(Homebrew::Overlay).not_to receive(:sync!)
        close_local_install
      end

      def close_local_install
        expect_lease_release
        abort_and_close
      end

      it "raises when Homebrew reports failure before commit" do
        allow(Homebrew).to receive(:failed?).and_return(false, true)
        session.start!(formula)
        expect { session.validate_install! }
          .to raise_error(Homebrew::Overlay::TransactionFailure, /failed before its private keg was committed/)
      end

      it "discards an uncommitted new keg and finalizes its mutation", :aggregate_failures do
        start_local_install
        expect(Homebrew::Overlay).to receive(:discard_local_keg!).with("foo", "2.0")
        expect(Homebrew::Overlay).to receive(:sync!).with(mutation: true)
        close_local_install
      end

      it "preserves a pre-existing local keg when installation aborts" do
        allow(Homebrew::Overlay).to receive(:local_keg_realization?).and_return(true)
        allow(Homebrew::Overlay).to receive(:sync!)
        session.start!(formula)
        expect(Homebrew::Overlay).not_to receive(:discard_local_keg!)
        session.abort!
      end
    end
  end

  context "with a writable administrator prefix" do
    before { allow(Homebrew::EnvConfig).to receive(:overlay?).and_return(true) }

    def install_native
      session.start!(formula)
      expect(session.managed?).to be(false)
      session.complete_native_install!
    end

    it "finishes its own mutation after native install work", :aggregate_failures do
      expect(Homebrew::Overlay).to receive(:begin_mutation!).ordered
      expect(Homebrew::Overlay).to receive(:bump_generation!).ordered
      install_native
    end

    it "leaves an outer mutation for its owner to finalize", :aggregate_failures do
      allow(Homebrew::Overlay).to receive(:mutation_active?).and_return(true)
      expect(Homebrew::Overlay).not_to receive(:begin_mutation!)
      expect(Homebrew::Overlay).not_to receive(:bump_generation!)
      install_native
    end
  end
end
