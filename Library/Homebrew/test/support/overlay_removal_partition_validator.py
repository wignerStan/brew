from pathlib import Path
import sys

uninstall = Path(sys.argv[1]).read_text(encoding="utf-8")
cleanup = Path(sys.argv[2]).read_text(encoding="utf-8")
autoremove = Path(sys.argv[3]).read_text(encoding="utf-8")
keg = Path(sys.argv[4]).read_text(encoding="utf-8")
partition = Path(sys.argv[5]).read_text(encoding="utf-8")

uninstall_start = uninstall.index("    def self.uninstall_kegs(")
uninstall_end = uninstall.index("\n    sig {", uninstall_start)
uninstall_method = uninstall[uninstall_start:uninstall_end]
def check_order(source, fragments):
    positions = [source.index(fragment) for fragment in fragments]
    if positions != sorted(positions) or len(set(positions)) != len(positions):
        raise SystemExit(f"mixed-rack force uninstall partition is out of order: {list(zip(fragments, positions))}")


check_order(partition, [
    "if force",
    "local_kegs = kegs.reject { |keg| inherited_keg?(keg.to_path) }",
    "errors << InheritedKegError.new(Pathname(kegs.fetch(0).to_path), base_prefix)",
    "local_kegs_by_rack[rack] = local_kegs",
    "kegs_by_rack = local_kegs_by_rack",
    "elsif (inherited_keg =",
    "raise InheritedKegError.new",
    "[kegs_by_rack, errors]",
])
check_order(uninstall_method, [
    "kegs_by_rack, overlay_errors = Overlay.partition_uninstall_kegs(kegs_by_rack, force:)",
    "handle_unsatisfied_dependents(kegs_by_rack",
    "kegs.each do |keg|",
    "overlay_errors.each",
])
force_body = partition[partition.index("if force"):partition.index("elsif (inherited_keg =")]
if "kegs_by_rack.values.flatten" in force_body or "raise InheritedKegError" in force_body:
    raise SystemExit("force uninstall rejects a mixed rack before selecting local kegs")

cleanup_start = cleanup.index("    def self.private_kegs(")
cleanup_end = cleanup.index("\n  end\nend\n\nrequire", cleanup_start)
cleanup_method = cleanup[cleanup_start:cleanup_end]
cleanup_required = [
    "local_kegs_by_full_name =",
    "formula.installed_kegs.reject { |keg| Homebrew::Overlay.inherited_keg?(keg.to_path) }",
    "local_kegs = private_kegs(formula) - removed_kegs",
    "preferred_local_kegs = local_kegs_by_full_name.transform_values",
    "kegs_by_full_name: preferred_local_kegs",
    "candidate_kegs = if Homebrew::Overlay.active?",
    "removable_formulae.flat_map { |formula| local_kegs_by_full_name.fetch(formula.full_name) }",
    "removable_formulae.flat_map { |formula| private_kegs(formula) }",
    "kegs_by_rack = candidate_kegs.group_by(&:rack)",
    "Uninstall.uninstall_kegs(kegs_by_rack, force: Homebrew::Overlay.active?)",
]
missing = [fragment for fragment in cleanup_required if fragment not in cleanup_method]
if missing:
    raise SystemExit(f"overlay autoremove no longer selects private kegs explicitly: {missing}")
if "formula.installed_kegs.any? do |keg|\n          Homebrew::Overlay.inherited_keg?" in cleanup_method:
    raise SystemExit("overlay autoremove again rejects a whole formula when any inherited keg exists")

autoremove_required = [
    "kegs_by_full_name: KegMap",
    "def self.removable_formulae(formulae, casks, kegs_by_full_name: {})",
    "InstalledDependents.names_of_dependencies_to_keep(formulae, formulae, kegs_by_full_name:)",
    "kegs_by_full_name.fetch(f.full_name) { f.any_installed_keg }",
]
missing = [fragment for fragment in autoremove_required if fragment not in autoremove]
if missing:
    raise SystemExit(f"autoremove cannot resolve metadata through the selected local keg: {missing}")

# An interrupted private uninstall must never leave opt/linked records pointing
# at a keg that has already been removed. Namespace cleanup must precede the
# destructive Cellar boundary, and inherited restoration must follow it.
keg_start = keg.index("  def uninstall(raise_failures: false, dry_run: false)")
keg_end = keg.index("\n  sig { void }\n  def ignore_interrupts_and_uninstall!", keg_start)
keg_method = keg[keg_start:keg_end]
keg_order = [
    "return if dry_run",
    "remove_opt_record if optlinked?",
    "remove_linked_keg_record if linked?",
    "FileUtils.rm_r(path)",
    "Homebrew::Overlay.restore_inherited_rack!(name)",
]
positions = [keg_method.index(fragment) for fragment in keg_order]
if positions != sorted(positions) or len(set(positions)) != len(positions):
    raise SystemExit(f"private uninstall crash-safe ordering regressed: {list(zip(keg_order, positions))}")
