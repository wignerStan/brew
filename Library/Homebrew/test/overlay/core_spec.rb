# typed: true
# frozen_string_literal: true

require "keg"
require "overlay"

RSpec.describe Homebrew::Overlay, :needs_linux do
  let(:root) { mktmpdir }
  let(:prefix) { root/"home/.linuxbrew" }
  let(:base_prefix) { root/"home/linuxbrew/.linuxbrew" }
  let(:formula) { instance_double(Formula, name: "foo", pkg_version: PkgVersion.parse("2.0")) }

  def user_cellar = prefix/"Cellar"
  def base_cellar = base_prefix/"Cellar"
  def base_generation = "a" * 64
  def state_file = prefix/"var/homebrew/overlay/view.state"
  def lock_path = prefix/"var/homebrew/locks/overlay-mutation.lock"

  before do
    user_cellar.mkpath
    base_cellar.mkpath
    (prefix/"var/homebrew/overlay/transactions").mkpath

    stub_const("HOMEBREW_PREFIX", prefix)
    stub_const("HOMEBREW_CELLAR", user_cellar)
    stub_const("HOMEBREW_LINKED_KEGS", prefix/"var/homebrew/linked")
    allow(Homebrew::EnvConfig).to receive_messages(
      overlay?:            true,
      overlay_active?:     true,
      overlay_base_prefix: base_prefix.to_s,
    )
    allow(described_class).to receive(:sync!)
    allow(described_class).to receive(:verify_base_generation!)
    described_class.clear_caches!
    # Reset the process-local exchange cache so each example probes independently.
    # rubocop:disable Homebrew/NoInstanceVariableAccessInTests
    described_class.instance_variable_set(:@atomic_exchange_supported, false)
    # rubocop:enable Homebrew/NoInstanceVariableAccessInTests
    allow(described_class).to receive(:atomic_exchange!) { |left, right| exchange(left, right) }
    Formula.clear_cache
    Keg.clear_cache
  end

  after do
    # Teardown must release the private lock without publishing a generation.
    # rubocop:disable Homebrew/NoSendInTests
    described_class.send(:release_mutation_lock!) if described_class.mutation_active?
    # rubocop:enable Homebrew/NoSendInTests
  end

  def add_base_formula(name, version)
    keg = base_cellar/name/version
    (keg/"bin").mkpath
    (keg/"bin"/name).write("base\n")
    rack = user_cellar/name
    FileUtils.ln_s(base_cellar/name, rack) if !rack.exist? && !rack.symlink?
    keg
  end

  def stage(transaction)
    (transaction.staging_version/"bin").mkpath
    (transaction.staging_version/"bin/foo").write("prefix=#{transaction.staging_version}\n")
    (transaction.staging_version/AbstractTab::FILENAME).write("{}\n")
    FileUtils.ln_s(transaction.staging_version/"bin/foo", transaction.staging_version/"absolute-link")
  end

  def begin_transaction!
    described_class.begin_formula_transaction(formula, base_generation:) ||
      raise("expected an overlay formula transaction")
  end

  def exchange(left, right)
    temporary = left.parent/".homebrew-overlay-rspec-exchange"
    left.rename(temporary)
    right.rename(left)
    temporary.rename(right)
  end

  def write_state(contents)
    state_file.binwrite(contents)
    state_file.chmod 0600
    described_class.clear_caches!
  end

  def link_to(target, path)
    path.dirname.mkpath
    FileUtils.ln_s(target, path)
    path
  end

  def managed_link(relative)
    target = base_prefix/relative
    link = link_to(target, prefix/relative)
    write_state("#{relative}\0#{target}\0")
    link
  end

  def with_replaced_file(path)
    opened = root/"opened"
    replacement = root/"replacement"
    replacement.binwrite(path.binread)
    replacement.chmod 0600
    flags = File::RDONLY | File::NOFOLLOW
    allow(File).to receive(:open).and_call_original
    expect(File).to receive(:open).with(path, flags).and_wrap_original do |original, *arguments|
      file = original.call(*arguments)
      path.rename(opened)
      replacement.rename(path)
      file
    end
    yield
  ensure
    if opened&.exist?
      path.unlink if path.exist? || path.symlink?
      opened.rename(path)
    end
  end

  def lock_available?(lock)
    system("flock", "-xn", lock.to_s, "-c", "true", out: File::NULL, err: File::NULL)
  end

  def record_directory_syncs
    parents = T.let([], T::Array[Pathname])
    allow(described_class).to receive(:fsync_directory!).and_wrap_original do |original, path, **options|
      parents << path
      original.call(path, **options)
    end
    parents
  end

  it "fsyncs each parent after publishing a new owned directory entry", :aggregate_failures do
    target = prefix/"durability/first/second"
    parents = record_directory_syncs
    described_class.ensure_owned_directory!(target)
    expect(parents).to eq([prefix, prefix/"durability", prefix/"durability/first"])
    expect(target).to be_a_directory
  end

  it "recognizes a symlinked administrator rack and keg as inherited", :aggregate_failures do
    add_base_formula("foo", "1.0")
    expect(described_class.inherited_rack?(user_cellar/"foo")).to be(true)
    expect(described_class.inherited_keg?(user_cellar/"foo/1.0")).to be(true)
    expect(described_class.local_realizations?("foo")).to be(false)
  end

  context "with inherited keg records" do
    let(:base_keg) { add_base_formula("foo", "1.0") }

    before do
      opt = link_to(base_keg, base_prefix/"opt/foo")
      linked = link_to(base_keg, base_prefix/"var/homebrew/linked/foo")
      link_to(opt, prefix/"opt/foo")
      link_to(linked, prefix/"var/homebrew/linked/foo")
      write_state("opt/foo\0#{opt}\0var/homebrew/linked/foo\0#{linked}\0")
    end

    it "resolves authorised double-hop opt and linked records", :aggregate_failures do
      keg = Keg.new(base_keg)
      expect(described_class.keg_record_target(prefix/"opt/foo")).to eq(base_keg)
      expect(described_class.keg_record_target(prefix/"var/homebrew/linked/foo")).to eq(base_keg)
      expect(keg).to be_optlinked
      expect(keg).to be_linked
    end
  end

  it "rejects a managed record whose final target escapes the base Cellar" do
    outside = root/"outside/foo/1.0"
    outside.mkpath
    link_to(outside, base_prefix/"opt/foo")
    expect(described_class.keg_record_target(managed_link("opt/foo"))).to be_nil
  end

  it "does not fully resolve an unmanaged user keg record" do
    intermediate = link_to(add_base_formula("foo", "1.0"), prefix/"unmanaged-intermediate")
    record = link_to(intermediate, prefix/"opt/foo")
    expect(described_class.keg_record_target(record)).to eq(intermediate)
  end

  context "with an administrator mutation lock" do
    let(:lock) { base_prefix/"var/homebrew/locks/overlay-mutation.lock" }

    before do
      lock.dirname.mkpath
      lock.write("")
      lock.chmod 0640
    end

    it "holds a descriptor-bound shared lease", :aggregate_failures do
      lease = described_class.acquire_base_mutation_lease
      expect(lock_available?(lock)).to be(false)
      described_class.release_base_mutation_lease(lease)
      expect(lock_available?(lock)).to be(true)
    end
  end

  def expect_exchange_probe
    mutation_active = T.let(false, T::Boolean)
    allow(described_class).to receive(:mutation_active?) { mutation_active }
    expect(described_class).to receive(:begin_mutation!) { mutation_active = true }
    expect(described_class).to receive(:sync!).with(mutation: true) { mutation_active = false }
    expect(described_class).to receive(:atomic_exchange!).twice { |left, right| exchange(left, right) }
  end

  it "probes atomic exchange on the active Cellar only once", :aggregate_failures do
    expect_exchange_probe
    2.times { described_class.ensure_atomic_exchange_supported! }
    expect(user_cellar/".homebrew-overlay-staging").to be_a_directory
    expect((user_cellar/".homebrew-overlay-staging").children).to be_empty
  end

  context "with a staged replacement" do
    let(:transaction) { begin_transaction! }

    def owner_lock = prefix/"var/homebrew/overlay/transactions/.locks/#{transaction.id}.lock"
    def journal = transaction.transaction_dir
    def final_marker = transaction.final_version/".brew-overlay-transaction"
    def base_version = "1.0"

    before do
      add_base_formula("foo", base_version)
      transaction
    end

    after { transaction.rollback! unless transaction.finished? }

    it "holds the owner lock during staging", :aggregate_failures do
      expect(owner_lock).to be_a_file
      expect(lock_available?(owner_lock)).to be(false)
    end

    it "stages the replacement without replacing the inherited rack", :aggregate_failures do
      expect(described_class.install_rack("foo")).to eq(transaction.staging_rack)
      expect(transaction.staging_rack).to be_a_directory
      expect(user_cellar/"foo").to be_a_symlink
      expect((user_cellar/"foo").realpath).to eq(base_cellar/"foo")
    end

    it "publishes a complete private journal", :aggregate_failures do
      expect(journal.parent/".new-#{transaction.id}").not_to exist
      expect(journal.stat.mode & 0777).to eq(0700)
      expect(journal.children.map { |path| path.basename.to_s }.sort).to eq(%w[base_generation formula state version])
      expect((journal/"state").read).to eq("staging\n")
      expect((journal/"base_generation").read).to eq("#{base_generation}\n")
    end

    it "protects every journal entry", :aggregate_failures do
      journal.children.each do |path|
        expect(path).to be_a_file
        expect(path).not_to be_a_symlink
        expect(path.stat.mode & 0777).to eq(0600)
      end
    end

    context "with a build subprocess" do
      before do
        described_class.unregister_transaction("foo", transaction)
        ENV["HOMEBREW_OVERLAY_INSTALL_TRANSACTION_ID"] = transaction.id
      end

      it "recovers only the matching staging rack", :aggregate_failures do
        expect(described_class.install_rack("foo")).to eq(transaction.staging_rack)
        expect(described_class.install_rack("other")).to be_nil
        transaction.staging_version.mkpath
        expect(described_class.valid_keg_path?(transaction.staging_version)).to be(true)
      end
    end

    def with_hard_link(path)
      peer = root/"peer"
      FileUtils.ln(path, peer)
      yield peer
    ensure
      peer.unlink if peer.exist?
      transaction.rollback!
    end

    def expect_failed_rollback
      expect { transaction.rollback! }
        .to raise_error(Homebrew::Overlay::TransactionFailure, /unsafe overlay transaction owner lock/)
      expect(journal).to be_a_directory
    end

    it "rejects hard-linked owner locks before cleanup", :aggregate_failures do
      with_hard_link(owner_lock) do |peer|
        expect_failed_rollback
        expect(peer.read).to eq("")
      end
      expect(transaction.finished?).to be(true)
    end

    def publish
      stage(transaction)
      transaction.publish!
    end

    context "with a published transaction" do
      before { publish }

      it "presents a native rack with private and inherited versions", :aggregate_failures do
        expect(described_class.install_rack("foo")).to be_nil
        expect(user_cellar/"foo").to be_a_directory
        expect(user_cellar/"foo").not_to be_a_symlink
        expect(user_cellar/"foo/1.0").to be_a_symlink
        expect((user_cellar/"foo/1.0").realpath).to eq(base_cellar/"foo/1.0")
      end

      it "relocates private content and preserves the replacement rack for rollback", :aggregate_failures do
        keg = user_cellar/"foo/2.0"
        expect(keg).to be_a_directory
        expect((keg/"bin/foo").read).to eq("prefix=#{keg}\n")
        expect((keg/"absolute-link").readlink).to eq(keg/"bin/foo")
        expect(transaction.replacement_rack).to be_a_symlink
      end

      it "commits the generation before retiring the transaction", :aggregate_failures do
        expect(final_marker).to exist
        expect(described_class).to receive(:sync!)
        transaction.commit!
        expect(final_marker).not_to exist
        expect((transaction.final_version/".brew-overlay-base-generation").read).to eq("#{base_generation}\n")
      end

      it "removes the journal and replacement rack on commit", :aggregate_failures do
        transaction.commit!
        expect(journal).not_to exist
        expect(transaction.replacement_rack).not_to exist
      end

      def expect_marker_rejection
        expect { transaction.commit! }.to raise_error(
          Homebrew::Overlay::TransactionFailure,
          /unsafe overlay formula transaction marker/,
        )
      end

      it "rejects a hard-linked transaction marker", :aggregate_failures do
        with_hard_link(final_marker) do |peer|
          expect_marker_rejection
          expect(peer.read).to eq("#{transaction.id}\n")
        end
        expect(transaction.finished?).to be(true)
      end

      it "rejects a transaction marker replaced after opening" do
        with_replaced_file(final_marker) { expect_marker_rejection }
      end
    end

    context "when restoring the same inherited version" do
      def base_version = "2.0"

      before { publish }

      it "has published a private directory before rollback", :aggregate_failures do
        expect(user_cellar/"foo").to be_a_directory
        expect(user_cellar/"foo/2.0").to be_a_directory
      end

      it "atomically restores the original rack on rollback", :aggregate_failures do
        transaction.rollback!
        expect(user_cellar/"foo").to be_a_symlink
        expect((user_cellar/"foo").realpath).to eq(base_cellar/"foo")
        expect((user_cellar/"foo/2.0").realpath).to eq(base_cellar/"foo/2.0")
        expect(journal).not_to exist
      end
    end

    it "discards staging without touching the inherited rack", :aggregate_failures do
      stage(transaction)
      transaction.rollback!
      expect(user_cellar/"foo").to be_a_symlink
      expect((user_cellar/"foo/1.0").realpath).to eq(base_cellar/"foo/1.0")
      expect(transaction.staging_version).not_to exist
    end

    def capture_publication_events
      events = []
      {
        durable_atomic_write!:     :write,
        fsync_directory!:          :fsync,
        fsync_tree!:               :fsync_tree,
        durable_unlink!:           :unlink,
        mark_reinstall_committed!: :reinstall_commit,
      }.each do |operation, kind|
        allow(described_class).to receive(operation).and_wrap_original do |original, *arguments, **options|
          events << [kind, *arguments]
          original.call(*arguments, **options)
        end
      end
      allow(described_class).to receive(:atomic_exchange!) do |left, right|
        events << [:exchange, left, right]
        exchange(left, right)
      end
      events
    end

    def expected_publication_events
      staged_marker = transaction.replacement_rack/transaction.version/".brew-overlay-transaction"
      base_marker = transaction.final_version/".brew-overlay-base-generation"
      state_file = journal/"state"
      [
        [:write, staged_marker, "#{transaction.id}\n"],
        [:fsync, transaction.staging_rack],
        [:fsync, transaction.replacement_rack],
        [:write, state_file, "publishing\n"],
        [:exchange, transaction.final_rack, transaction.replacement_rack],
        [:write, state_file, "published\n"],
        [:fsync_tree, transaction.final_version],
        [:write, base_marker, "#{base_generation}\n"],
        [:write, state_file, "committing\n"],
        [:reinstall_commit, "foo", "2.0", transaction.final_version],
        [:unlink, final_marker],
        [:write, state_file, "committed\n"],
      ]
    end

    it "persists publication metadata before advancing journal states" do
      events = capture_publication_events
      publish
      transaction.commit!
      positions = expected_publication_events.map { |event| events.index(event) }
      expect(positions).to eq(positions.compact.sort)
    end
  end

  context "with a symlinked staging directory" do
    let(:outside) { root/"outside-staging" }

    before do
      add_base_formula("foo", "1.0")
      outside.mkpath
      link_to(outside, user_cellar/".homebrew-overlay-staging")
    end

    it "rejects the transaction without writing through the symlink", :aggregate_failures do
      expect { described_class.begin_formula_transaction(formula, base_generation:) }
        .to raise_error(Homebrew::Overlay::TransactionFailure, /unsafe overlay directory component/)
      expect(outside.children).to be_empty
    end
  end

  it "does not stage over an existing local realization" do
    add_base_formula("foo", "1.0")
    (user_cellar/"foo").unlink
    (user_cellar/"foo/1.5").mkpath

    expect(described_class.begin_formula_transaction(formula, base_generation:)).to be_nil
  end

  it "distinguishes real local kegs from inherited versions", :aggregate_failures do
    add_base_formula("foo", "1.0")

    expect(described_class.local_keg_realization?("foo", "1.0")).to be(false)
    (user_cellar/"foo").unlink
    (user_cellar/"foo/2.0").mkpath
    expect(described_class.local_keg_realization?("foo", "2.0")).to be(true)
  end

  context "with an inherited version in a private rack" do
    let(:base_keg) { add_base_formula("foo", "1.0") }

    before do
      base_keg
      (user_cellar/"foo").unlink
      link_to(base_keg, user_cellar/"foo/1.0")
    end

    it "collapses an inherited-only rack back to the base rack", :aggregate_failures do
      expect(described_class.restore_inherited_rack!("foo")).to be(true)
      expect(user_cellar/"foo").to be_a_symlink
      expect((user_cellar/"foo").realpath).to eq(base_keg.parent)
    end

    it "rejects installing through an inherited version symlink" do
      (user_cellar/"foo/2.0").mkpath
      expect { described_class.validate_local_install_target!("foo", "1.0") }
        .to raise_error(Homebrew::Overlay::TransactionFailure, /Refusing to install through that symlink/)
    end
  end

  context "with a new local keg replacing an inherited rack" do
    let(:base_keg) { add_base_formula("foo", "1.0") }

    def local_keg = user_cellar/"foo/2.0"

    before do
      base_keg
      (user_cellar/"foo").unlink
      local_keg.mkpath
      (local_keg/"payload").write("local\n")
    end

    it "discards only the local keg and restores the inherited view", :aggregate_failures do
      expect(described_class).to receive(:sync!)
      expect(described_class.discard_local_keg!("foo", "2.0")).to be(true)
      expect(local_keg).not_to exist
      expect(base_keg).to exist
    end
  end

  it "never discards an inherited keg", :aggregate_failures do
    base_keg = add_base_formula("foo", "1.0")
    expect(described_class.discard_local_keg!("foo", "1.0")).to be(false)
    expect(base_keg).to exist
  end

  context "with a local keg" do
    let(:local_keg) { user_cellar/"foo/2.0" }

    def marker = local_keg/Homebrew::Overlay::BASE_GENERATION_MARKER

    before do
      local_keg.mkpath
      allow(described_class).to receive(:current_base_generation).and_return(base_generation)
    end

    it "records and detects administrator base-generation drift", :aggregate_failures do
      described_class.record_base_generation!(local_keg, base_generation)
      expect(described_class.base_generation_drift).to be_empty
      allow(described_class).to receive(:current_base_generation).and_return("b" * 64)
      expect(described_class.base_generation_drift).to eq([local_keg])
    end

    it "treats a marker replaced after opening as drift" do
      described_class.record_base_generation!(local_keg, base_generation)
      with_replaced_file(marker) { expect(described_class.base_generation_drift).to eq([local_keg]) }
    end

    it "rejects unsafe administrator base-generation markers" do
      FileUtils.ln_s(root/"outside", marker)
      expect { described_class.record_base_generation!(local_keg, base_generation) }
        .to raise_error(Homebrew::Overlay::TransactionFailure, /unsafe administrator base-generation marker/)
    end
  end

  it "maps base-store kegs into the active prefix Cellar" do
    base_keg = add_base_formula("foo", "1.0")
    expect(described_class.logical_keg_path(base_keg.realpath)).to eq(user_cellar/"foo/1.0")
  end

  it "reads relative NUL-delimited managed link state", :aggregate_failures do
    link = managed_link("opt/foo")
    expect(described_class.remove_inherited_prefix_link!(link)).to be(true)
    expect(link).not_to be_a_symlink
  end

  it "recognizes an exact inherited binary link" do
    (base_prefix/"bin").mkpath
    (base_prefix/"bin/foo").write("base\n")
    expect(described_class.remove_inherited_prefix_link!(managed_link("bin/foo"))).to be(true)
  end

  it "recognizes an exact inherited cask link" do
    (base_prefix/"Caskroom/demo").mkpath
    expect(described_class.remove_inherited_prefix_link!(managed_link("Caskroom/demo"))).to be(true)
  end

  def expect_invalid_link(link)
    expect { described_class.remove_inherited_prefix_link!(link) }
      .to raise_error(Homebrew::Overlay::TransactionFailure, /invalid overlay view state/)
    expect(link).to be_a_symlink
  end

  it "rejects a state record for the user brew launcher" do
    expect_invalid_link(managed_link("bin/brew"))
  end

  it "rejects managed link state replaced after opening", :aggregate_failures do
    link = managed_link("opt/foo")
    expect { with_replaced_file(state_file) { described_class.remove_inherited_prefix_link!(link) } }
      .to raise_error(Homebrew::Overlay::TransactionFailure, /unsafe overlay view state/)
    expect(link).to be_a_symlink
  end

  it "rejects non-base managed link state" do
    link = managed_link("opt/foo")
    write_state("opt/foo\0#{root}/outside/foo\0")
    expect_invalid_link(link)
  end

  it "rejects duplicate managed link records" do
    link = managed_link("opt/foo")
    write_state(state_file.binread * 2)
    expect_invalid_link(link)
  end

  context "with a symlinked mutation-state directory" do
    let(:outside) { root/"outside" }

    before do
      FileUtils.rm_rf(prefix/"var")
      outside.mkpath
      link_to(outside, prefix/"var")
    end

    it "leaves the external directory untouched", :aggregate_failures do
      expect { described_class.begin_mutation! }
        .to raise_error(Homebrew::Overlay::TransactionFailure, /unsafe overlay directory component/)
      expect(outside/"homebrew/locks/overlay-mutation.lock").not_to exist
    end
  end

  context "with a hard-linked mutation lock" do
    let(:victim) { root/"lock-victim" }

    before do
      lock_path.dirname.mkpath
      victim.write("unchanged\n")
      victim.chmod 0600
      FileUtils.ln(victim, lock_path)
    end

    it "rejects the lock without modifying its peer", :aggregate_failures do
      expect { described_class.begin_mutation! }
        .to raise_error(Homebrew::Overlay::TransactionFailure, /unsafe overlay mutation lock/)
      expect(victim.read).to eq("unchanged\n")
      expect(victim.stat.mode & 0777).to eq(0600)
    end
  end

  def expect_generation_command(action, finalize: false)
    script = HOMEBREW_LIBRARY_PATH/"utils/overlay.sh"
    descriptor = Homebrew::Overlay::MUTATION_LOCK_DESCRIPTOR
    expected = { "HOMEBREW_OVERLAY_MUTATION_LOCK_FD" => descriptor.to_s }
    expected["HOMEBREW_OVERLAY_FINALIZE_MUTATION"] = "1" if finalize
    expect(described_class).to receive(:run_overlay_command!).ordered do |env, *args, file_descriptors:|
      expect(env).to include(expected)
      expect(args).to eq(["/bin/bash", script, action, prefix.to_s])
      expect(file_descriptors.fetch(descriptor)).to be_a(File)
    end
  end

  def begin_locked_mutation
    described_class.begin_mutation!
    expect(described_class.mutation_active?).to be(true)
    expect(lock_available?(lock_path)).to be(false)
  end

  it "marks the prefix dirty before advancing its generation", :aggregate_failures do
    expect_generation_command("--mark-generation-dirty")
    expect_generation_command("--bump-generation", finalize: true)
    begin_locked_mutation
    described_class.bump_generation!
    expect(described_class.mutation_active?).to be(false)
  end
end
