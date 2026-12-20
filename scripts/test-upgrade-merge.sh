#!/usr/bin/env bash
set -euo pipefail

# Upgrade behaviour with a harness baseline: unmodified files update in place,
# local edits merge with kit changes, overlapping edits become candidates,
# --upgrade-plan --json predicts all of it without writing, and --rollback
# undoes an upgrade. "Kit v2" is a copy of the bundle with edited templates.
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/upgrade-merge-test.XXXXXX")"
TMP_ROOT="$(cd "$TMP_ROOT" && pwd -P)"
trap 'rm -rf "$TMP_ROOT"' EXIT

fail() {
  printf 'upgrade-merge-test: FAIL: %s\n' "$*" >&2
  exit 1
}

need_contains() {
  [[ "$1" == *"$2"* ]] || fail "$3: missing '$2'"
}

need_not_contains() {
  [[ "$1" != *"$2"* ]] || fail "$3: unexpected '$2'"
}

file_mode() {
  python3 -I -S -c 'import os, stat, sys; print(oct(stat.S_IMODE(os.stat(sys.argv[1]).st_mode)))' "$1"
}

KIT_V1="$ROOT_DIR/agent-bootstrap"
KIT_V2="$TMP_ROOT/kit-v2"
cp -R "$KIT_V1" "$KIT_V2"
TEMPLATES=docs/agent-configs/bootstrap-multi-agent-project/templates
MERGE_REL="$TEMPLATES/base/README.md"
CONFLICT_REL="$TEMPLATES/overlays/generic.md"
UPDATE_REL="$TEMPLATES/overlays/python.md"
BASELINE=.tools/agent-state/harness-baseline/files
printf '\nKit v2 note.\n' >> "$KIT_V2/templates/base/README.md"
printf '\nKit v2 generic.\n' >> "$KIT_V2/templates/overlays/generic.md"
printf '\nKit v2 python.\n' >> "$KIT_V2/templates/overlays/python.md"

generate() {
  local kit="$1" target="$2"
  shift 2
  bash "$kit/bootstrap-multi-agent-project.sh" --target "$target" --workflow full "$@" 2>&1
}

tree_digest() {
  (cd "$1" && find . -path ./.tools -prune -o -type f -print | LC_ALL=C sort | xargs shasum -a 256) | shasum -a 256
}

upgrade_id() {
  printf '%s\n' "$1" | sed -n 's/^Upgrade id: \([0-9-]*\) .*/\1/p' | tail -n1
}

target="$TMP_ROOT/target"
mkdir -p "$target"
generate "$KIT_V1" "$target" >/dev/null
[[ -f "$target/$BASELINE/$MERGE_REL" ]] || fail "generation must record a baseline"
rerun_out="$(generate "$KIT_V1" "$target")"
need_contains "$rerun_out" "Existing file up to date: $target/scripts/agent-hook.sh" "unchanged preset hook is up to date"
[[ -z "$(find "$target/scripts" -name 'agent-hook.sh.*' -print -quit)" ]] ||
  fail "an unchanged preset hook must not leave candidates or backups"

# A-2, A-3. The old settings lack a kit key. Even a disjoint local
# change must stay separate when a parent is a link.
settings=.claude/settings.json
stamp=20990201-000000
for kind in clean edited; do
  folder="$TMP_ROOT/parent-$kind"
  cp -a "$target" "$folder"
  mkdir "$folder/config"
  mv "$folder/.claude" "$folder/config/claude"
  ln -s config/claude "$folder/.claude"
  printf '{}\n' > "$folder/$BASELINE/$settings"
  cp "$folder/$BASELINE/$settings" "$folder/$settings"
  if [[ "$kind" == edited ]]; then
    printf '{"localSetting":true}\n' > "$folder/$settings"
  fi
  cp "$folder/$settings" "$TMP_ROOT/$kind.before"
  AGENT_BOOTSTRAP_STAMP="$stamp" generate "$KIT_V1" "$folder" >/dev/null
done
for kind in clean edited; do
  folder="$TMP_ROOT/parent-$kind"
  cmp -s "$TMP_ROOT/$kind.before" "$folder/$settings" || fail "linked $kind settings changed"
  cmp -s "$target/$settings" "$folder/$settings.generated.$stamp" || fail "missing $kind settings candidate"
  [[ "$(cat "$folder/$BASELINE/$settings")" == '{}' ]] || fail "linked $kind baseline advanced"
  grep -q '"apply_state": "pending"' "$folder/docs/agent-configs/agent-bootstrap.lock.json" ||
    fail "the lock missed the new $kind settings candidate"
done

# A-7. Neither direct promotion route may cut a leaf link or cross a
# linked parent. A regular sibling still promotes.
promote="$TMP_ROOT/parent-clean"
mv "$promote/AGENTS.md" "$promote/own.md"
ln -s own.md "$promote/AGENTS.md"
printf 'replacement\n' > "$promote/AGENTS.md.generated.$stamp"
printf 'replacement\n' > "$promote/CLAUDE.md.generated.$stamp"
for mode in plain only; do
  opts=()
  if [[ "$mode" == only ]]; then opts=(--only "$settings" --only AGENTS.md); fi
  apply_out="$(generate "$KIT_V1" "$promote" --apply-candidates ${opts[@]+"${opts[@]}"})"
  need_contains "$apply_out" "$settings.generated.$stamp" "linked parent candidate skipped"
  need_contains "$apply_out" "Skipped 2 unsafe generated candidate" "$mode unsafe count"
  need_not_contains "$apply_out" "No generated candidates to apply" "$mode unsafe candidates exist"
  [[ -L "$promote/AGENTS.md" && -f "$promote/AGENTS.md.generated.$stamp" ]] || fail "$mode cut a leaf link"
  [[ "$(cat "$promote/CLAUDE.md")" == replacement ]] || fail "regular candidate not promoted"
  [[ -f "$promote/$settings.generated.$stamp" && "$(cat "$promote/$BASELINE/$settings")" == '{}' ]] ||
    fail "$mode promoted a linked candidate or advanced its baseline"
done

# A trailing slash at the root gives read -a an empty array on Bash 3.2.
(
  # shellcheck source=/dev/null
  source "$KIT_V1/lib/core.sh"
  TARGET_DIR="$promote"
  for dir in "$TARGET_DIR" "$TARGET_DIR/" "$TARGET_DIR/config/"; do
    if harness_path_is_link "$dir"; then fail "unexpected linked path: $dir"; fi
  done
  harness_path_is_link "$TARGET_DIR/.claude/" || fail "trailing slash hid a linked directory"
)

# Kept and unchanged scripts keep their mode, even for a linked leaf.
# A nested linked parent allows new files and executable candidates.
modes="$TMP_ROOT/modes"
cp -a "$target" "$modes"
ln -s modes "$TMP_ROOT/root-alias"
mv "$modes/scripts/githooks" "$modes/hooks"
ln -s ../hooks "$modes/scripts/githooks"
mv "$modes/scripts/agent-hook.sh" "$modes/own-hook"
ln -s ../own-hook "$modes/scripts/agent-hook.sh"
printf '# old hook\n' > "$modes/hooks/pre-push"
cp "$modes/hooks/pre-push" "$modes/$BASELINE/scripts/githooks/pre-push"
mv "$modes/.claude" "$modes/surface"
ln -s surface "$modes/.claude"
rm "$modes/surface/README.md"
mv "$modes/scripts" "$modes/bin"
ln -s bin "$modes/scripts"
printf '# local\n' >> "$modes/bin/agent-guard.sh"
rm "$modes/bin/agent-seats.sh"
chmod 600 "$modes/own-hook" "$modes/bin/agent-guard.sh" "$modes/bin/agent-tier.py" "$modes/hooks/pre-push"
AGENT_BOOTSTRAP_STAMP="$stamp" generate "$KIT_V1" "$TMP_ROOT/root-alias" >/dev/null
python3 -B - "$modes" "$stamp" <<'PY' || fail "linked script modes or missing files"
import os, stat, sys
os.chdir(sys.argv[1])
for path in ("own-hook", "bin/agent-guard.sh", "bin/agent-tier.py", "hooks/pre-push"):
    assert stat.S_IMODE(os.stat(path).st_mode) == 0o600, path
for path in ("bin/agent-seats.sh", "hooks/pre-push.generated." + sys.argv[2]):
    assert os.stat(path).st_mode & 0o111, path
assert os.path.isfile("surface/README.md")
PY

# A required lock update under a linked directory is a conflict even on
# refresh and reset. Its candidate is journaled and the old lock stays.
lock_path=docs/agent-configs/agent-bootstrap.lock.json
pin_out="$(generate "$KIT_V1" "$target" --refresh-lock --keep "$lock_path" --project-name changed)"
need_contains "$pin_out" "Pinned file left untouched" "pinned refresh"
need_not_contains "$pin_out" "Refreshed" "pinned refresh"
cmp -s "$target/$lock_path" "$target/$BASELINE/$lock_path" || fail "pinned refresh changed lock"
for mode in ordinary reset refresh; do
  folder="$TMP_ROOT/lock-$mode"
  cp -a "$target" "$folder"
  mv "$folder/docs/agent-configs" "$folder/config"
  ln -s ../config "$folder/docs/agent-configs"
  printf '{"version":"1900.01.01.0"}\n' > "$folder/$lock_path"
  cp "$folder/$lock_path" "$folder/$BASELINE/$lock_path"
  opts=()
  case "$mode" in reset) opts=(--force) ;; refresh) opts=(--refresh-lock) ;; esac
  if result="$(AGENT_BOOTSTRAP_STAMP="$stamp" generate "$KIT_V1" "$folder" ${opts[@]+"${opts[@]}"})"; then
    fail "$mode claimed a linked lock update succeeded"
  fi
  need_not_contains "$result" "Refreshed docs/" "$mode lock failure"
  need_contains "$result" "$lock_path" "$mode lock diagnostic"
  [[ -f "$folder/$lock_path.generated.$stamp" ]] || fail "$mode missing lock candidate"
  grep -q 1900 "$folder/$lock_path" || fail "$mode moved the lock"
  cmp -s "$folder/$lock_path" "$folder/$BASELINE/$lock_path" || fail "$mode moved the lock baseline"
  grep -Fq "candidate"$'\t'"$lock_path.generated.$stamp" "$folder/.tools/agent-state/harness-baseline/upgrades/$stamp/journal.tsv" ||
    fail "$mode missing lock candidate journal"
done

# Inject filesystem errors at publication, after the collision check. The
# fallback must not replace a competing creator or swallow other I/O errors.
publish_bin="$TMP_ROOT/publish-bin"
mkdir "$publish_bin"
cat >"$publish_bin/python3" <<'SH'
#!/bin/sh
case "$*" in
  *".generated."*".tmp."*)
    exec "$REAL_PYTHON" -I -S -c '
import errno, os, sys
def fail_sync(fd):
    raise OSError(errno.EIO, "sync")
def no_link(src, dst):
    error = os.environ["LINK_ERROR"]
    if error == "sync":
        os.fsync = fail_sync
        error = "EPERM"
    if error == "race":
        with open(dst, "x") as f:
            f.write("other")
        error = "EPERM"
    raise OSError(getattr(errno, error), error)
os.link = no_link
while sys.argv[1] in ("-I", "-S"):
    sys.argv.pop(1)
command = sys.argv.pop(1)
exec(sys.argv.pop(1) if command == "-c" else sys.stdin.read())
' "$@" ;;
esac
exec "$REAL_PYTHON" "$@"
SH
chmod +x "$publish_bin/python3"
for error in EPERM ENOTSUP EOPNOTSUPP EMLINK EXDEV EIO sync race; do
  publish="$TMP_ROOT/publish-$error"
  mkdir -p "$publish/scripts"
  printf 'mine\n' >"$publish/scripts/agent-hook.sh"
  dest="$publish/scripts/agent-hook.sh.generated.$stamp"
  rc=0
  result="$(REAL_PYTHON="$(command -v python3)" LINK_ERROR="$error" PATH="$publish_bin:$PATH" \
    AGENT_BOOTSTRAP_STAMP="$stamp" generate "$KIT_V1" "$publish")" || rc=$?
  case "$error" in
    EIO|sync|race)
      [[ "$rc" -eq 1 ]] || fail "$error should fail publication"
      need_contains "$result" "cannot publish candidate" "$error publication"
      if [[ "$error" == race ]]; then
        [[ "$(cat "$dest")" == other ]] || fail "lost the competing candidate"
      else
        [[ ! -e "$dest" ]] || fail "$error published a candidate"
      fi
      [[ -f "$publish/AGENTS.md" ]] || fail "expected an earlier write"
      generate "$KIT_V1" "$publish" --rollback "$stamp" >/dev/null || fail "$error rollback failed"
      [[ ! -e "$publish/AGENTS.md" ]] || fail "$error rollback kept an earlier write"
      ;;
    *)
      if [[ "$rc" -ne 0 || ! -x "$dest" ]] || ! cmp -s "$target/scripts/agent-hook.sh" "$dest"; then
        fail "$error fallback failed: $(tail -3 <<<"$result")"
      fi
      ;;
  esac
  [[ "$(cat "$publish/scripts/agent-hook.sh")" == mine ]] || fail "$error changed the original"
  if compgen -G "$dest.tmp.*" >/dev/null; then fail "$error leaked a temporary file"; fi
done

# A dangling leaf stays unsafe. Neither a directory, a link nor a file at
# the candidate name may receive an overwrite or a temporary file.
collision="$TMP_ROOT/collision"
mkdir -p "$collision"
ln -s missing "$collision/AGENTS.md"
AGENT_BOOTSTRAP_STAMP="$stamp" generate "$KIT_V1" "$collision" >/dev/null
[[ -L "$collision/AGENTS.md" && -f "$collision/AGENTS.md.generated.$stamp" ]] || fail "dangling leaf replaced"
for kind in file link directory; do
  dest="$collision/AGENTS.md.generated.20990202-000000"
  case "$kind" in
    file) printf 'sentinel\n' > "$dest" ;;
    link) ln -s CLAUDE.md "$dest" ;;
    directory) mkdir "$dest" ;;
  esac
  if AGENT_BOOTSTRAP_STAMP=20990202-000000 generate "$KIT_V1" "$collision" >/dev/null; then
    fail "wrote over a candidate $kind"
  fi
  case "$kind" in
    file) [[ "$(cat "$dest")" == sentinel ]] || fail "stamp collision overwritten"; rm "$dest" ;;
    link) [[ -L "$dest" ]] || fail "candidate link replaced"; rm "$dest" ;;
    directory) rmdir "$dest" || fail "candidate directory received a file" ;;
  esac
done
for bad in "$TMP_ROOT/external" "$collision/build"; do
  mkdir -p "$bad"
  mv "$collision/.claude" "$bad/original"
  ln -s "$bad" "$collision/.claude"
  if generate "$KIT_V1" "$collision" --force >/dev/null; then fail "accepted unsafe parent $bad"; fi
  [[ ! -e "$bad/settings.json" ]] || fail "wrote outside the eligible tree"
  rm "$collision/.claude"
  mv "$bad/original" "$collision/.claude"
done

# Local edits: one above the kit change (mergeable), one at the same place
# (conflict), and one in a file the kit does not change (kept).
v1_update="$(cat "$target/$UPDATE_REL")"
printf 'Local note.\n%s\n' "$(cat "$target/$MERGE_REL")" > "$target/$MERGE_REL"
local_merge="$(cat "$target/$MERGE_REL")"
printf '\nLocal generic.\n' >> "$target/$CONFLICT_REL"
local_conflict="$(cat "$target/$CONFLICT_REL")"
printf '\nuser drift\n' >> "$target/AGENTS.md"

before="$(tree_digest "$target")"
plan="$(bash "$KIT_V2/bootstrap-multi-agent-project.sh" --target "$target" --upgrade-plan --json)"
[[ "$(tree_digest "$target")" == "$before" ]] || fail "--upgrade-plan --json must not change the target"
python3 - "$plan" "$MERGE_REL" "$CONFLICT_REL" "$UPDATE_REL" <<'PY' || fail "upgrade plan classifies files: $plan"
import json, sys
plan = json.loads(sys.argv[1])
actions = {item["path"]: item["action"] for item in plan["files"]}
expected = {sys.argv[2]: "merge", sys.argv[3]: "conflict", sys.argv[4]: "update", "AGENTS.md": "kept"}
assert plan["schema"] == "agent-bootstrap-upgrade-plan/v1", plan["schema"]
assert plan["baseline"] == "present", plan["baseline"]
for path, action in expected.items():
    assert actions.get(path) == action, (path, actions.get(path), action)
PY

upgrade_out="$(generate "$KIT_V2" "$target")"
id="$(upgrade_id "$upgrade_out")"
[[ -n "$id" ]] || fail "upgrade must print its id: $upgrade_out"
need_contains "$upgrade_out" "Merged kit changes into local edits: $target/$MERGE_REL" "merge log"
need_contains "$upgrade_out" "Updated unmodified file: $target/$UPDATE_REL" "update log"
need_contains "$upgrade_out" "Kept local edits (kit output unchanged): $target/AGENTS.md" "kept log"
merged="$(cat "$target/$MERGE_REL")"
need_contains "$merged" "Local note." "merge keeps the local edit"
need_contains "$merged" "Kit v2 note." "merge brings the kit change"
need_contains "$(cat "$target/$UPDATE_REL")" "Kit v2 python." "unmodified file is updated in place"
[[ "$(cat "$target/$CONFLICT_REL")" == "$local_conflict" ]] || fail "conflicting file must keep local content"
[[ -n "$(find "$target/$TEMPLATES/overlays" -name 'generic.md.generated.*' -print -quit)" ]] ||
  fail "conflict must produce a candidate"
for rel in "$MERGE_REL" "$UPDATE_REL" AGENTS.md; do
  [[ -z "$(find "$target" -path "$target/.tools" -prune -o -path "$target/$rel.generated.*" -print -quit)" ]] ||
    fail "$rel must not produce a candidate"
done
need_contains "$(cat "$target/AGENTS.md")" "user drift" "kept file keeps local edits"
need_contains "$(cat "$target/$BASELINE/$MERGE_REL")" "Kit v2 note." "baseline follows the merged kit output"
need_not_contains "$(cat "$target/$BASELINE/$MERGE_REL")" "Local note." "baseline stores kit output only"

# Rollback restores the pre-upgrade files and baseline, once.
rollback_out="$(bash "$KIT_V2/bootstrap-multi-agent-project.sh" --target "$target" --rollback "$id")" ||
  fail "rollback failed: $rollback_out"
[[ "$(cat "$target/$MERGE_REL")" == "$local_merge" ]] || fail "rollback must restore the locally edited file"
[[ "$(cat "$target/$UPDATE_REL")" == "$v1_update" ]] || fail "rollback must restore the updated file"
[[ -z "$(find "$target/$TEMPLATES/overlays" -name 'generic.md.generated.*' -print -quit)" ]] ||
  fail "rollback must remove the candidate it created"
need_not_contains "$(cat "$target/$BASELINE/$MERGE_REL")" "Kit v2 note." "rollback restores the baseline"
if bash "$KIT_V2/bootstrap-multi-agent-project.sh" --target "$target" --rollback "$id" >/dev/null 2>&1; then
  fail "a second rollback of the same upgrade must be refused"
fi
if bash "$KIT_V2/bootstrap-multi-agent-project.sh" --target "$target" --rollback 19990101-000000 >/dev/null 2>&1; then
  fail "rollback of an unknown id must fail"
fi

# A file edited after the upgrade is kept by rollback (exit 3).
sleep 1
upgrade_out="$(generate "$KIT_V2" "$target")"
id="$(upgrade_id "$upgrade_out")"
printf '\nedited after upgrade\n' >> "$target/$UPDATE_REL"
set +e
partial_out="$(bash "$KIT_V2/bootstrap-multi-agent-project.sh" --target "$target" --rollback "$id" 2>&1)"
partial_rc=$?
set -e
[[ "$partial_rc" == 3 ]] || fail "partial rollback must exit 3, got $partial_rc: $partial_out"
need_contains "$partial_out" "kept $UPDATE_REL: changed after the upgrade" "partial rollback names the kept file"
need_contains "$(cat "$target/$UPDATE_REL")" "edited after upgrade" "partial rollback keeps later edits"

# Legacy target without a baseline keeps the candidate flow; applying the
# candidate adopts it as the baseline.
legacy="$TMP_ROOT/legacy"
mkdir -p "$legacy"
generate "$KIT_V1" "$legacy" >/dev/null
rm -rf "$legacy/.tools/agent-state/harness-baseline"
generate "$KIT_V2" "$legacy" >/dev/null
[[ "$(cat "$legacy/$UPDATE_REL")" == "$v1_update" ]] || fail "without a baseline an existing file is not overwritten"
[[ -n "$(find "$legacy/$TEMPLATES/overlays" -name 'python.md.generated.*' -print -quit)" ]] ||
  fail "without a baseline a changed file becomes a candidate"
bash "$KIT_V2/bootstrap-multi-agent-project.sh" --target "$legacy" --apply-candidates --only "$UPDATE_REL" >/dev/null
cmp -s "$legacy/$UPDATE_REL" "$legacy/$BASELINE/$UPDATE_REL" || fail "applied candidate must become the baseline"

# A linked baseline directory is never read or written through.
linked="$TMP_ROOT/linked"
outside="$TMP_ROOT/outside-baseline"
mkdir -p "$linked"
generate "$KIT_V1" "$linked" >/dev/null
mv "$linked/$BASELINE" "$outside"
printf 'OUTSIDE-BASELINE-SENTINEL\n' > "$outside/$UPDATE_REL"
outside_before="$(cd "$outside" && find . -type f -print | LC_ALL=C sort | xargs shasum -a 256)"
ln -s "$outside" "$linked/$BASELINE"
linked_out="$(generate "$KIT_V2" "$linked")"
need_contains "$linked_out" "refusing unsafe harness state path" "linked baseline is refused"
[[ "$(cd "$outside" && find . -type f -print | LC_ALL=C sort | xargs shasum -a 256)" == "$outside_before" ]] ||
  fail "a linked baseline must not be written through"
need_not_contains "$(cat "$linked/$UPDATE_REL")" "OUTSIDE-BASELINE-SENTINEL" "linked baseline content stays unread"

# No overwrite: plain --apply-candidates keeps a locally edited file, --only
# replaces it, --keep pins it, and the JSON plan carries the three hashes.
sha_of() {
  shasum -a 256 "$1" | awk '{print $1}'
}
need_contains "$(bash "$KIT_V2/bootstrap-multi-agent-project.sh" --help)" "--keep PATH" "usage lists --keep"
GONE_REL="$TEMPLATES/overlays/node_js.md"
guard="$TMP_ROOT/guard"
mkdir -p "$guard"
generate "$KIT_V1" "$guard" >/dev/null
printf '\nLocal generic.\n' >> "$guard/$CONFLICT_REL"
cp "$guard/$CONFLICT_REL" "$TMP_ROOT/guard-local"
v1_update_sha="$(sha_of "$guard/$UPDATE_REL")"
v1_conflict_sha="$(sha_of "$guard/$BASELINE/$CONFLICT_REL")"
v1_gone_sha="$(sha_of "$guard/$BASELINE/$GONE_REL")"
rm "$guard/$GONE_REL"
plan="$(bash "$KIT_V2/bootstrap-multi-agent-project.sh" --target "$guard" --upgrade-plan --json)"
generate "$KIT_V2" "$guard" >/dev/null
candidate="$(find "$guard/$TEMPLATES/overlays" -name 'generic.md.generated.*' -print | LC_ALL=C sort | tail -n1)"
[[ -n "$candidate" ]] || fail "an edited file with a conflicting kit change must get a candidate"
cp "$candidate" "$TMP_ROOT/guard-candidate"
python3 - "$plan" "$UPDATE_REL" "$CONFLICT_REL" "$GONE_REL" \
  "$v1_update_sha" "$(sha_of "$guard/$UPDATE_REL")" \
  "$v1_conflict_sha" "$(sha_of "$TMP_ROOT/guard-local")" "$(sha_of "$candidate")" \
  "$v1_gone_sha" "$(sha_of "$guard/$GONE_REL")" <<'PY' || fail "upgrade plan JSON carries the three hashes: $plan"
import json, re, sys
plan = json.loads(sys.argv[1])
files = {item["path"]: item for item in plan["files"]}
update, conflict, gone = sys.argv[2:5]
v1_update, v2_update, v1_conflict, local_conflict, candidate, v1_gone, v2_gone = sys.argv[5:12]
def hashes(rel):
    item = files[rel]
    return item["baseline_sha256"], item["local_sha256"], item["new_sha256"]
assert files[update]["action"] == "update", files[update]
assert hashes(update) == (v1_update, v1_update, v2_update), hashes(update)
assert files[conflict]["action"] == "conflict", files[conflict]
assert hashes(conflict) == (v1_conflict, local_conflict, candidate), hashes(conflict)
assert files[gone]["action"] == "create", files[gone]
assert hashes(gone) == (v1_gone, None, v2_gone), hashes(gone)
for item in plan["files"]:
    for key in ("baseline_sha256", "local_sha256", "new_sha256"):
        assert item[key] is None or re.fullmatch("[0-9a-f]{64}", item[key]), (item, key)
PY

printf 'Kit candidate for an unedited file.\n' > "$guard/$UPDATE_REL.generated.20990101-000000"
apply_out="$(bash "$KIT_V2/bootstrap-multi-agent-project.sh" --target "$guard" --apply-candidates)"
need_contains "$apply_out" "kept local edits: $CONFLICT_REL (name it with --only to replace)" "plain apply names the edited file"
cmp -s "$guard/$CONFLICT_REL" "$TMP_ROOT/guard-local" || fail "plain --apply-candidates must keep a locally edited file"
cmp -s "$candidate" "$TMP_ROOT/guard-candidate" || fail "plain --apply-candidates must keep the candidate of an edited file"
need_contains "$apply_out" "Applied generated candidate $UPDATE_REL.generated.20990101-000000 -> $UPDATE_REL" \
  "plain apply still replaces a file equal to its baseline"
[[ "$(cat "$guard/$UPDATE_REL")" == "Kit candidate for an unedited file." ]] || fail "unedited file must take its candidate"

bash "$KIT_V2/bootstrap-multi-agent-project.sh" --target "$guard" --apply-candidates --only "$CONFLICT_REL" >/dev/null
cmp -s "$guard/$CONFLICT_REL" "$TMP_ROOT/guard-candidate" || fail "--only must replace the named edited file"
[[ ! -e "$candidate" ]] || fail "--only must consume the candidate"
backup="$(find "$guard/$TEMPLATES/overlays" -name 'generic.md.bak.*' -print | LC_ALL=C sort | tail -n1)"
[[ -n "$backup" ]] || fail "--only must keep a backup"
cmp -s "$backup" "$TMP_ROOT/guard-local" || fail "the --only backup must hold the local file"

# A pin: kit v1 would change the file again, but --keep leaves it, its
# baseline and its candidates alone in plans, previews and generation.
printf '\nPinned local.\n' >> "$guard/$CONFLICT_REL"
cp "$guard/$CONFLICT_REL" "$TMP_ROOT/guard-pinned"
cp "$guard/$BASELINE/$CONFLICT_REL" "$TMP_ROOT/guard-pinned-base"
keep_plan="$(bash "$KIT_V1/bootstrap-multi-agent-project.sh" --target "$guard" --upgrade-plan --json --keep "./$CONFLICT_REL")"
python3 - "$keep_plan" "$CONFLICT_REL" "$(sha_of "$TMP_ROOT/guard-pinned")" <<'PY' || fail "JSON plan classifies a pinned file: $keep_plan"
import json, sys
plan = json.loads(sys.argv[1])
item = {entry["path"]: entry for entry in plan["files"]}[sys.argv[2]]
assert item["action"] == "pinned", item
assert item["local_sha256"] == sys.argv[3], item
assert plan["counts"].get("pinned") == 1, plan["counts"]
PY
need_contains "$(bash "$KIT_V1/bootstrap-multi-agent-project.sh" --target "$guard" --upgrade-plan --keep "$CONFLICT_REL")" \
  "pinned $CONFLICT_REL" "text plan lists the pinned file"
need_not_contains "$(bash "$KIT_V1/bootstrap-multi-agent-project.sh" --target "$guard" --diff --keep "$CONFLICT_REL")" \
  "--- $CONFLICT_REL" "diff leaves a pinned file out"
generate "$KIT_V1" "$guard" --keep "$CONFLICT_REL" >/dev/null
cmp -s "$guard/$CONFLICT_REL" "$TMP_ROOT/guard-pinned" || fail "--keep must leave the file byte-identical"
[[ -z "$(find "$guard/$TEMPLATES/overlays" -name 'generic.md.generated.*' -print -quit)" ]] ||
  fail "--keep must not write a candidate"
cmp -s "$guard/$BASELINE/$CONFLICT_REL" "$TMP_ROOT/guard-pinned-base" || fail "--keep must leave the baseline alone"
if bash "$KIT_V1/bootstrap-multi-agent-project.sh" --target "$guard" --upgrade-plan --keep ../outside >/dev/null 2>&1; then
  fail "--keep must refuse a path outside the target"
fi

# The lock is machine state: without a baseline a changed lock is rewritten in
# place (with its backup), never left behind as a candidate.
LOCK_REL=docs/agent-configs/agent-bootstrap.lock.json
lockless="$TMP_ROOT/lockless"
mkdir -p "$lockless"
generate "$KIT_V1" "$lockless" >/dev/null
rm -rf "${lockless:?}/.tools/agent-state/harness-baseline"
python3 -B - "$lockless/$LOCK_REL" <<'PY'
import json, sys
doc = json.load(open(sys.argv[1], encoding="utf-8"))
doc["version"] = "1900.01.01.0"
open(sys.argv[1], "w", encoding="utf-8").write(json.dumps(doc, indent=2) + "\n")
PY
generate "$KIT_V1" "$lockless" >/dev/null
[[ -z "$(find "$lockless/docs/agent-configs" -name 'agent-bootstrap.lock.json.generated.*' -print -quit)" ]] ||
  fail "a changed lock without a baseline must not become a candidate"
need_contains "$(cat "$lockless/$LOCK_REL")" "\"version\": \"$(sed -n '1p' "$KIT_V1/VERSION")\"" "the lock is rewritten to the kit version"
[[ -n "$(find "$lockless/docs/agent-configs" -name 'agent-bootstrap.lock.json.bak.*' -print -quit)" ]] ||
  fail "the rewritten lock keeps its backup"

# An edited JSON output whose kit output did not change is kept: no candidate,
# the local edit stays, and the plan says kept.
SETTINGS_REL=.claude/settings.json
jsonkept="$TMP_ROOT/json-kept"
mkdir -p "$jsonkept"
generate "$KIT_V1" "$jsonkept" >/dev/null
python3 -B - "$jsonkept/$SETTINGS_REL" <<'PY'
import json, sys
doc = json.load(open(sys.argv[1], encoding="utf-8"))
doc["localSetting"] = True
open(sys.argv[1], "w", encoding="utf-8").write(json.dumps(doc, indent=2) + "\n")
PY
cp "$jsonkept/$SETTINGS_REL" "$TMP_ROOT/settings-local"
plan="$(bash "$KIT_V1/bootstrap-multi-agent-project.sh" --target "$jsonkept" --upgrade-plan --json)"
python3 - "$plan" "$SETTINGS_REL" <<'PY' || fail "an edited JSON file with unchanged kit output is planned as kept: $plan"
import json, sys
item = {entry["path"]: entry for entry in json.loads(sys.argv[1])["files"]}[sys.argv[2]]
assert item["action"] == "kept", item
PY
kept_out="$(generate "$KIT_V1" "$jsonkept")"
need_contains "$kept_out" "Kept local edits (kit output unchanged): $jsonkept/$SETTINGS_REL" "JSON kept log"
[[ -z "$(find "$jsonkept/.claude" -name 'settings.json.generated.*' -print -quit)" ]] ||
  fail "an edited JSON file with unchanged kit output must not get a candidate"
cmp -s "$jsonkept/$SETTINGS_REL" "$TMP_ROOT/settings-local" || fail "the kept JSON file keeps its local edit"

# An edited .claude/settings.json merges with a kit change, like a text file,
# when the three-way merge is clean and its result is valid JSON. Edits at the
# same place, or a result that is not JSON, stay a candidate. "Kit v3" changes
# the Stop hook line of the settings template.
KIT_V3="$TMP_ROOT/kit-v3"
cp -R "$KIT_V1" "$KIT_V3"
python3 -B - "$KIT_V3/lib/writers-docs.sh" <<'PY' || fail "cannot make kit v3"
import sys
text = open(sys.argv[1], encoding="utf-8").read()
assert text.count('"timeout": 360 }') == 2, text.count('"timeout": 360 }')
open(sys.argv[1], "w", encoding="utf-8").write(text.replace('"timeout": 360 }', '"timeout": 420 }'))
PY
# settings_edit <target> <old> <new>: one local text edit in settings.json.
settings_edit() {
  python3 -B - "$1/$SETTINGS_REL" "$2" "$3" <<'PY' || fail "cannot edit settings.json in $1"
import sys
text = open(sys.argv[1], encoding="utf-8").read()
assert text.count(sys.argv[2]) >= 1, sys.argv[2]
open(sys.argv[1], "w", encoding="utf-8").write(text.replace(sys.argv[2], sys.argv[3], 1))
PY
}
settings_plan() { # settings_plan <target> <action> [kit]
  local plan
  plan="$(bash "${3:-$KIT_V3}/bootstrap-multi-agent-project.sh" --target "$1" --upgrade-plan --json)"
  python3 - "$plan" "$SETTINGS_REL" "$2" <<'PY' || fail "settings.json in $1 must be planned as $2: $plan"
import json, sys
item = {entry["path"]: entry for entry in json.loads(sys.argv[1])["files"]}[sys.argv[2]]
assert item["action"] == sys.argv[3], item
PY
}
# A linked settings file is never replaced, even when it matches the
# baseline: the preview and the run give a candidate and the link stays.
linkbase="$TMP_ROOT/json-linked-base"
mkdir -p "$linkbase"
generate "$KIT_V1" "$linkbase" >/dev/null
mv "$linkbase/$SETTINGS_REL" "$linkbase/my-settings.json"
chmod 600 "$linkbase/my-settings.json"
cp -p "$linkbase/my-settings.json" "$TMP_ROOT/linkbase-before"
ln -s ../my-settings.json "$linkbase/$SETTINGS_REL"
settings_plan "$linkbase" conflict
generate "$KIT_V3" "$linkbase" >/dev/null
[[ -L "$linkbase/$SETTINGS_REL" ]] || fail "a linked settings file matching the baseline must stay a link"
cmp -s "$linkbase/my-settings.json" "$TMP_ROOT/linkbase-before" || fail "the link target must stay as it is"
ls "$linkbase/$SETTINGS_REL".generated.* >/dev/null 2>&1 || fail "the kit change goes to a candidate beside the link"
# A read-only kit file the kit updates keeps its mode.
readonly_kit="$TMP_ROOT/readonly-kit-file"
mkdir -p "$readonly_kit"
generate "$KIT_V1" "$readonly_kit" >/dev/null
chmod 400 "$readonly_kit/$UPDATE_REL"
generate "$KIT_V2" "$readonly_kit" >/dev/null
grep -q 'Kit v2 python.' "$readonly_kit/$UPDATE_REL" || fail "a read-only unmodified kit file must be updated"
[[ "$(file_mode "$readonly_kit/$UPDATE_REL")" == 0o400 ]] || fail "an updated read-only file must keep its mode"
chmod 600 "$readonly_kit/$UPDATE_REL"
# a. A local edit away from the kit change: merged, valid JSON, no candidate.
jsonmerge="$TMP_ROOT/json-merge"
mkdir -p "$jsonmerge"
generate "$KIT_V1" "$jsonmerge" >/dev/null
settings_edit "$jsonmerge" 'agent-hook.sh claude-pretool" }' 'agent-hook.sh claude-pretool", "timeout": 30 }'
settings_plan "$jsonmerge" merge
merge_out="$(generate "$KIT_V3" "$jsonmerge")"
need_contains "$merge_out" "Merged kit changes into local edits: $jsonmerge/$SETTINGS_REL" "settings.json merge log"
python3 -B - "$jsonmerge/$SETTINGS_REL" <<'PY' || fail "the merged settings.json must hold both changes as valid JSON"
import json, sys
doc = json.load(open(sys.argv[1], encoding="utf-8"))
commands = [hook for event in doc["hooks"].values() for group in event for hook in group["hooks"]]
assert any(hook.get("timeout") == 30 and hook["command"].endswith("claude-pretool") for hook in commands), commands
assert [hook["timeout"] for hook in commands if hook["command"].endswith("close-out")] == [420], commands
PY
[[ -z "$(find "$jsonmerge/.claude" -name 'settings.json.generated.*' -print -quit)" ]] ||
  fail "a merged settings.json must not get a candidate"
# b. A local edit at the place the kit changes: a candidate, the local file stays.
jsonclash="$TMP_ROOT/json-clash"
mkdir -p "$jsonclash"
generate "$KIT_V1" "$jsonclash" >/dev/null
settings_edit "$jsonclash" '"timeout": 360 }' '"timeout": 300 }'
cp "$jsonclash/$SETTINGS_REL" "$TMP_ROOT/settings-clash"
settings_plan "$jsonclash" conflict
generate "$KIT_V3" "$jsonclash" >/dev/null
[[ -n "$(find "$jsonclash/.claude" -name 'settings.json.generated.*' -print -quit)" ]] ||
  fail "overlapping settings.json edits must leave a candidate"
cmp -s "$jsonclash/$SETTINGS_REL" "$TMP_ROOT/settings-clash" || fail "a settings.json conflict must keep the local file"
# c. A clean merge whose result is not JSON (the local file has a comment): a candidate.
jsonbad="$TMP_ROOT/json-bad"
mkdir -p "$jsonbad"
generate "$KIT_V1" "$jsonbad" >/dev/null
settings_edit "$jsonbad" '"hooks": {' '"hooks": { // mine'
cp "$jsonbad/$SETTINGS_REL" "$TMP_ROOT/settings-bad"
settings_plan "$jsonbad" conflict
generate "$KIT_V3" "$jsonbad" >/dev/null
[[ -n "$(find "$jsonbad/.claude" -name 'settings.json.generated.*' -print -quit)" ]] ||
  fail "a merge that is not valid JSON must leave a candidate"
cmp -s "$jsonbad/$SETTINGS_REL" "$TMP_ROOT/settings-bad" || fail "a settings.json that is not JSON must stay as it is"
# d. A line merge that repeats a key: the project added "permissions" at the
# top, "kit v4" adds one at the end. A parser would keep the last one only, so
# the line merge is refused and the parsed merge keeps both sides' rules.
KIT_V4="$TMP_ROOT/kit-v4"
cp -R "$KIT_V1" "$KIT_V4"
python3 -B - "$KIT_V4/lib/writers-docs.sh" <<'PY' || fail "cannot make kit v4"
import sys
text = open(sys.argv[1], encoding="utf-8").read()
old = '"timeout": 360 }\n\t        ]\n\t      }\n\t    ]\n\t  }\n}\n'
assert text.count(old) == 2, text.count(old)
new = old[:-len("\n}\n")] + ',\n  "permissions": { "allow": ["Bash(git status)"] }\n}\n'
open(sys.argv[1], "w", encoding="utf-8").write(text.replace(old, new))
PY
jsondup="$TMP_ROOT/json-dup"
mkdir -p "$jsondup"
generate "$KIT_V1" "$jsondup" >/dev/null
settings_edit "$jsondup" '  "hooks": {' '  "permissions": { "deny": ["Read(./.env)"] },'$'\n''  "hooks": {'
cp "$jsondup/$SETTINGS_REL" "$TMP_ROOT/settings-dup"
settings_plan "$jsondup" merge "$KIT_V4"
generate "$KIT_V4" "$jsondup" >/dev/null
[[ -z "$(find "$jsondup/.claude" -name 'settings.json.generated.*' -print -quit)" ]] ||
  fail "a parsed merge of both permissions must not leave a candidate"
python3 -B -c 'import json, sys
assert json.load(open(sys.argv[1]))["permissions"] == {"deny": ["Read(./.env)"], "allow": ["Bash(git status)"]}' \
  "$jsondup/$SETTINGS_REL" || fail "both permission rules must survive: $(cat "$jsondup/$SETTINGS_REL")"
# f. A tool reformatted the file (jq, format-on-save) and the project added a
# rule: every line differs from the baseline, so the parsed merge takes it.
jsonfmt="$TMP_ROOT/json-fmt"
mkdir -p "$jsonfmt"
generate "$KIT_V1" "$jsonfmt" >/dev/null
python3 -B - "$jsonfmt/$SETTINGS_REL" <<'PY' || fail "cannot reformat settings.json"
import json, sys
doc = json.load(open(sys.argv[1], encoding="utf-8"))
doc["permissions"] = {"allow": ["Bash(npm test)"]}
open(sys.argv[1], "w", encoding="utf-8").write(json.dumps(doc, indent=4) + "\n")
PY
settings_plan "$jsonfmt" merge
generate "$KIT_V3" "$jsonfmt" >/dev/null
[[ -z "$(find "$jsonfmt/.claude" -name 'settings.json.generated.*' -print -quit)" ]] ||
  fail "a reformatted settings.json must merge without a candidate"
python3 -B - "$jsonfmt/$SETTINGS_REL" <<'PY' || fail "the reformatted merge must hold both changes: $(cat "$jsonfmt/$SETTINGS_REL")"
import json, sys
doc = json.load(open(sys.argv[1], encoding="utf-8"))
assert doc["permissions"] == {"allow": ["Bash(npm test)"]}, doc
commands = [hook for event in doc["hooks"].values() for group in event for hook in group["hooks"]]
assert [hook["timeout"] for hook in commands if hook["command"].endswith("close-out")] == [420], commands
PY
# g. An install into a project that has its own settings.json (no kit hooks,
# no baseline): the kit's hooks join the project's settings.
jsonown="$TMP_ROOT/json-own"
mkdir -p "$jsonown/.claude"
printf '{\n  "permissions": { "allow": ["Bash(npm test)"] },\n  "hooks": { "Stop": [{ "hooks": [{ "type": "command", "command": "echo mine" }] }] }\n}\n' \
  >"$jsonown/$SETTINGS_REL"
generate "$KIT_V1" "$jsonown" >/dev/null
[[ -z "$(find "$jsonown/.claude" -name 'settings.json.generated.*' -print -quit)" ]] ||
  fail "a project's own settings.json must take the kit's hooks without a candidate"
python3 -B - "$jsonown/$SETTINGS_REL" <<'PY' || fail "the project's settings and the kit hooks must both stay: $(cat "$jsonown/$SETTINGS_REL")"
import json, sys
doc = json.load(open(sys.argv[1], encoding="utf-8"))
assert doc["permissions"] == {"allow": ["Bash(npm test)"]}, doc
stop = [hook["command"] for group in doc["hooks"]["Stop"] for hook in group["hooks"]]
assert stop[0] == "echo mine" and any(c.endswith("close-out") for c in stop), stop
assert any(h["command"].endswith("claude-pretool") for g in doc["hooks"]["PreToolUse"] for h in g["hooks"]), doc
PY
# The next kit change merges into it once more: the project's hook stays and no
# kit hook is doubled.
generate "$KIT_V3" "$jsonown" >/dev/null
[[ -z "$(find "$jsonown/.claude" -name 'settings.json.generated.*' -print -quit)" ]] ||
  fail "the second upgrade of a merged project settings file must not leave a candidate"
python3 -B - "$jsonown/$SETTINGS_REL" <<'PY' || fail "the second upgrade must keep the project's hook once: $(cat "$jsonown/$SETTINGS_REL")"
import json, sys
doc = json.load(open(sys.argv[1], encoding="utf-8"))
stop = [(hook["command"], hook.get("timeout")) for group in doc["hooks"]["Stop"] for hook in group["hooks"]]
assert stop[0] == ("echo mine", None) and [t for c, t in stop if c.endswith("close-out")] == [420], stop
for event, groups in doc["hooks"].items():
    commands = [h["command"] for g in groups for h in g["hooks"]]
    # PreToolUse runs the pretool hook once per matcher group.
    assert event == "PreToolUse" or len(commands) == len(set(commands)), (event, commands)
PY
# A permission that names the kit's hook script is not a kit hook.
jsonperm="$TMP_ROOT/json-perm"
mkdir -p "$jsonperm/.claude"
printf '{\n  "permissions": { "allow": ["Read(./scripts/agent-hook.sh)"] }\n}\n' >"$jsonperm/$SETTINGS_REL"
generate "$KIT_V1" "$jsonperm" >/dev/null
[[ -z "$(find "$jsonperm/.claude" -name 'settings.json.generated.*' -print -quit)" ]] ||
  fail "a permission naming the hook script must not make the project's settings a kit file"
# Lists the parsed merge cannot settle: a repeated entry or a kit reorder is a
# conflict; an entry the kit adds lands beside its neighbour in the kit's list.
(
  # shellcheck source=/dev/null
  source "$KIT_V1/lib/core.sh"
  lists="$TMP_ROOT/json-lists"
  mkdir -p "$lists"
  merge_case() { # base local new: prints the merged list "x", or conflict
    printf '%s\n' "$1" >"$lists/base"
    printf '%s\n' "$2" >"$lists/local"
    printf '%s\n' "$3" >"$lists/new"
    if harness_json_struct_merge "$lists/local" "$lists/base" "$lists/new" "$lists/merged"; then
      python3 -B -c 'import json, sys; print(json.dumps(json.load(open(sys.argv[1]))["x"]))' "$lists/merged"
    else
      printf 'conflict\n'
    fi
  }
  [[ "$(merge_case '{"x":["a","b"]}' '{"x":["a","a","b","u"]}' '{"x":["b"]}')" == conflict ]] ||
    fail "a repeated list entry must be a conflict"
  [[ "$(merge_case '{"x":["a","b"]}' '{"x":["a","u","b"]}' '{"x":["b","a"]}')" == conflict ]] ||
    fail "a list the kit reordered must be a conflict"
  [[ "$(merge_case '{"x":["a","b"]}' '{"x":["a","u","b"]}' '{"x":["A2","b"]}')" == '["A2", "u", "b"]' ]] ||
    fail "a replaced kit entry keeps its place"
  [[ "$(merge_case '{"x":["k360"]}' '{"x":["k360","mine"]}' '{"x":["k420"]}')" == '["k420", "mine"]' ]] ||
    fail "a replaced kit entry stays ahead of the project entry that followed it"
  [[ "$(merge_case '{"x":["a","b"]}' '{"x":["a","b","u"]}' '{"x":["a","b","c"]}')" == '["a", "b", "c", "u"]' ]] ||
    fail "an added kit entry follows its neighbour"
  # No clear place: two replaced entries with a project entry between them,
  # an added entry whose neighbours are gone, kit entries the project reordered.
  [[ "$(merge_case '{"x":["a","b"]}' '{"x":["a","u","b"]}' '{"x":["x","y"]}')" == conflict ]] ||
    fail "replaced entries around a project entry must be a conflict"
  [[ "$(merge_case '{"x":["a","b","c"]}' '{"x":["b","u","c"]}' '{"x":["x","a","b","c"]}')" == conflict ]] ||
    fail "an added entry without its neighbour must be a conflict"
  [[ "$(merge_case '{"x":["a","b"]}' '{"x":["b","u","a"]}' '{"x":["a","x","b"]}')" == conflict ]] ||
    fail "kit entries the project reordered must be a conflict"
  # Kit entries the kit deletes go wherever they stand; an entry the project
  # already has keeps the kit's order for the next one.
  [[ "$(merge_case '{"x":["a","b"]}' '{"x":["a","u","b"]}' '{"x":[]}')" == '["u"]' ]] ||
    fail "deleted kit entries around a project entry leave the project entry"
  [[ "$(merge_case '{"x":["c"]}' '{"x":["c","f"]}' '{"x":["c","f","s"]}')" == '["c", "f", "s"]' ]] ||
    fail "an added entry follows the one before it in the kit's list"
  # A clean line merge that repeats an entry (a hook would run twice) is no
  # merge; a project's own repeated entry stays as it is.
  python3 -B - "$lists" <<'PY'
import json, sys
from pathlib import Path
d = Path(sys.argv[1])
first = {"hooks": [{"type": "command", "command": "first"}]}
close = {"hooks": [{"type": "command", "command": "close-out"}]}
second = {"hooks": [{"type": "command", "command": "second"}]}
for name, items in (("lbase", [close]), ("llocal", [first, close]), ("lnew", [close, first, second])):
    (d / name).write_text(json.dumps({"hooks": {"Stop": items}}, indent=2) + "\n")
(d / "obase").write_text('{\n  "x": [\n    "d",\n    "d"\n  ]\n}\n')
(d / "olocal").write_text('{\n  "x": [\n    "d",\n    "d"\n  ]\n}\n')
(d / "onew").write_text('{\n  "x": [\n    "d",\n    "d"\n  ],\n  "y": 1\n}\n')
PY
  ! harness_json_merge "$lists/llocal" "$lists/lbase" "$lists/lnew" "$lists/lmerged" ||
    fail "a line merge that repeats a hook entry must not merge: $(cat "$lists/lmerged")"
  harness_json_merge "$lists/olocal" "$lists/obase" "$lists/onew" "$lists/omerged" ||
    fail "a project's own repeated entry must not stop a line merge"
  # The project already placed an entry the kit adds elsewhere: the kit's order
  # cannot hold, so it is a conflict (a candidate), as before list merging.
  [[ "$(merge_case '{"x":["c"]}' '{"x":["f","c"]}' '{"x":["c","f","s"]}')" == conflict ]] ||
    fail "an entry the project placed against the kit's order must be a conflict"
) || exit 1
# A temporary copy is private from the start: with chmod failing, a private
# file the kit replaces never becomes readable.
(
  # shellcheck source=/dev/null
  source "$KIT_V1/lib/core.sh"
  private="$TMP_ROOT/private-temp"
  mkdir -p "$private"
  TARGET_DIR="$(cd "$private" && pwd -P)"
  FORCE=true BACKUP=false DRY_RUN=false CANDIDATE_ON_CONFLICT=false STAMP=20261215-000002 WORKFLOW_PRESET=full
  umask 022
  printf 'old\n' >"$TARGET_DIR/secret.md"
  chmod 600 "$TARGET_DIR/secret.md"
  # shellcheck disable=SC2329  # called by write_file
  chmod() { return 1; }
  printf 'new\n' | write_file "$TARGET_DIR/secret.md"
  unset -f chmod
  [[ "$(cat "$TARGET_DIR/secret.md")" == new ]] || fail "the private file must be replaced"
  [[ "$(file_mode "$TARGET_DIR/secret.md")" == 0o600 ]] || fail "a failed chmod must leave the replaced file private"
) || exit 1
# e. The same inside an object, asked of the merge helper itself.
(
  # shellcheck source=/dev/null
  source "$KIT_V1/lib/core.sh"
  dup="$TMP_ROOT/json-nested"
  mkdir -p "$dup"
  printf '{\n  "hooks": {\n    "a": 1,\n    "b": 2,\n    "c": 3\n  }\n}\n' >"$dup/base"
  printf '{\n  "hooks": {\n    "mine": true,\n    "a": 1,\n    "b": 2,\n    "c": 3\n  }\n}\n' >"$dup/local"
  printf '{\n  "hooks": {\n    "a": 1,\n    "b": 2,\n    "c": 3,\n    "kit": true\n  }\n}\n' >"$dup/new"
  harness_json_merge "$dup/local" "$dup/base" "$dup/new" "$dup/merged" || fail "two different keys must merge"
  python3 -B -c 'import json, sys
assert json.load(open(sys.argv[1]))["hooks"] == {"mine": True, "a": 1, "b": 2, "c": 3, "kit": True}' "$dup/merged" \
    || fail "the merge must hold both keys: $(cat "$dup/merged")"
  printf '{\n  "hooks": {\n    "a": 1,\n    "b": 2,\n    "c": 3,\n    "mine": false\n  }\n}\n' >"$dup/new"
  if harness_json_merge "$dup/local" "$dup/base" "$dup/new" "$dup/merged"; then
    fail "a merge that repeats a key inside an object must be refused: $(cat "$dup/merged")"
  fi
) || exit 1

# h. A project's own CLAUDE.md (no @AGENTS.md import) is kept on install and
# gains the import line once, with a backup; --rollback takes it back out.
ownmd="$TMP_ROOT/own-claude-md"
mkdir -p "$ownmd"
printf '# Our rules\n\nRead AGENTS.md first.\n' >"$ownmd/CLAUDE.md"
own_out="$(generate "$KIT_V1" "$ownmd")"
[[ "$(sed -n '1p' "$ownmd/CLAUDE.md")" == "@AGENTS.md" ]] || fail "a project's CLAUDE.md must gain the import: $(cat "$ownmd/CLAUDE.md")"
grep -qx '# Our rules' "$ownmd/CLAUDE.md" || fail "the project's CLAUDE.md text must stay"
ls "$ownmd"/CLAUDE.md.bak.* >/dev/null 2>&1 || fail "the import must keep a backup of CLAUDE.md"
bash "$KIT_V1/bootstrap-multi-agent-project.sh" --target "$ownmd" --rollback "$(upgrade_id "$own_out")" >/dev/null 2>&1 ||
  fail "rollback of the import run failed"
[[ "$(cat "$ownmd/CLAUDE.md")" == "$(printf '# Our rules\n\nRead AGENTS.md first.')" ]] ||
  fail "rollback must restore the project's CLAUDE.md: $(cat "$ownmd/CLAUDE.md")"
generate "$KIT_V1" "$ownmd" >/dev/null
generate "$KIT_V1" "$ownmd" >/dev/null
[[ "$(grep -c '^@AGENTS.md$' "$ownmd/CLAUDE.md")" -eq 1 ]] || fail "the import is added once"
# A private CRLF file keeps its mode and line endings; a private settings file
# merged with the kit's hooks keeps its mode too.
crlf="$TMP_ROOT/crlf-claude-md"
mkdir -p "$crlf/.claude"
printf '# Ours\r\nrule\r\n' >"$crlf/CLAUDE.md"
printf '{"permissions": {"allow": ["Bash(ls)"]}}\n' >"$crlf/$SETTINGS_REL"
chmod 600 "$crlf/CLAUDE.md" "$crlf/$SETTINGS_REL"
generate "$KIT_V1" "$crlf" >/dev/null
[[ "$(head -n 1 "$crlf/CLAUDE.md")" == $'@AGENTS.md\r' ]] || fail "the import must follow CRLF line endings"
for file in "$crlf/CLAUDE.md" "$crlf/$SETTINGS_REL"; do
  [[ "$(file_mode "$file")" == 0o600 ]] || fail "a private file must stay private: $file"
done
# A pinned CLAUDE.md or a link is only reported.
pinned="$TMP_ROOT/pinned-claude-md"
mkdir -p "$pinned"
printf '# Pinned\n' >"$pinned/CLAUDE.md"
need_contains "$(generate "$KIT_V1" "$pinned" --keep CLAUDE.md)" "CLAUDE.md does not import AGENTS.md" "a pinned CLAUDE.md is reported"
[[ "$(cat "$pinned/CLAUDE.md")" == "# Pinned" ]] || fail "a pinned CLAUDE.md must stay as it is"
linked="$TMP_ROOT/linked-claude-md"
mkdir -p "$linked"
printf '# Linked\n' >"$linked/mine.md"
ln -s mine.md "$linked/CLAUDE.md"
generate "$KIT_V1" "$linked" >/dev/null
[[ -L "$linked/CLAUDE.md" && "$(cat "$linked/mine.md")" == "# Linked" ]] || fail "a linked CLAUDE.md must stay a link to an unchanged file"
plan="$(bash "$KIT_V1/bootstrap-multi-agent-project.sh" --target "$linked" --upgrade-plan --json)"
python3 - "$plan" <<'PY' || fail "a linked CLAUDE.md must not be planned as gaining the import: $plan"
import json, sys
item = {entry["path"]: entry for entry in json.loads(sys.argv[1])["files"]}["CLAUDE.md"]
assert "adds_import" not in item and item["action"] != "merge", item
PY
# Any linked kit file, not only settings: a kit change goes to a candidate.
linkmd="$TMP_ROOT/linked-kit-file"
mkdir -p "$linkmd"
generate "$KIT_V1" "$linkmd" >/dev/null
mv "$linkmd/$UPDATE_REL" "$linkmd/mine-python.md"
ln -s "$(python3 -c 'import os, sys; print(os.path.relpath(sys.argv[1], os.path.dirname(sys.argv[2])))' "$linkmd/mine-python.md" "$linkmd/$UPDATE_REL")" "$linkmd/$UPDATE_REL"
cp "$linkmd/mine-python.md" "$TMP_ROOT/mine-python-before"
generate "$KIT_V2" "$linkmd" >/dev/null
[[ -L "$linkmd/$UPDATE_REL" ]] || fail "a linked kit file the kit changes must stay a link"
cmp -s "$linkmd/mine-python.md" "$TMP_ROOT/mine-python-before" || fail "the linked kit file's target must stay as it is"
ls "$linkmd/$UPDATE_REL".generated.* >/dev/null 2>&1 || fail "a linked kit file gets a candidate beside it"
# The preview sees a link as the real run does. A linked AGENTS.md the kit
# changes gets a candidate before the lock is written, so the lock records a
# pending candidate: the plan lists that lock write, and the gate counts it.
kit_v3="$TMP_ROOT/kit-v3"
cp -R "$KIT_V1" "$kit_v3"
sed -i.orig 's/^## Startup Context Budget$/## Startup Context Budget (v3)/' "$kit_v3/lib/writers-docs.sh"
linkagents="$TMP_ROOT/linked-agents-md"
mkdir -p "$linkagents"
generate "$KIT_V1" "$linkagents" >/dev/null
mv "$linkagents/AGENTS.md" "$linkagents/our-agents.md"
ln -s our-agents.md "$linkagents/AGENTS.md"
[[ "$(sed -n 's/.*"apply_state": "\([^"]*\)".*/\1/p' "$linkagents/docs/agent-configs/agent-bootstrap.lock.json")" == complete ]] ||
  fail "the linked AGENTS.md fixture must start with no pending candidate"
plan="$(bash "$kit_v3/bootstrap-multi-agent-project.sh" --target "$linkagents" --workflow full --upgrade-plan --json)"
python3 - "$plan" <<'PY' || fail "a linked file's candidate and the lock it changes must be in the plan: $plan"
import json, sys
items = {entry["path"]: entry for entry in json.loads(sys.argv[1])["files"]}
assert items["AGENTS.md"]["action"] == "conflict", items["AGENTS.md"]
assert items["docs/agent-configs/agent-bootstrap.lock.json"]["action"] != "unchanged", items["docs/agent-configs/agent-bootstrap.lock.json"]
PY
generate "$kit_v3" "$linkagents" >/dev/null
[[ -L "$linkagents/AGENTS.md" ]] || fail "a linked AGENTS.md must stay a link"
grep -q '"apply_state": "pending"' "$linkagents/docs/agent-configs/agent-bootstrap.lock.json" ||
  fail "the real run records the pending candidate, as the plan said"
# A read-only CLAUDE.md, or one pinned before and edited since (a stale pin),
# is only reported too.
readonly_md="$TMP_ROOT/readonly-claude-md"
mkdir -p "$readonly_md"
printf '# Read only\n' >"$readonly_md/CLAUDE.md"
chmod 400 "$readonly_md/CLAUDE.md"
need_contains "$(generate "$KIT_V1" "$readonly_md")" "CLAUDE.md does not import AGENTS.md" "a read-only CLAUDE.md is reported"
[[ "$(cat "$readonly_md/CLAUDE.md")" == "# Read only" ]] || fail "a read-only CLAUDE.md must stay as it is"
chmod 600 "$readonly_md/CLAUDE.md"
stale="$TMP_ROOT/stale-pin-claude-md"
mkdir -p "$stale/.tools/agent-state"
printf '# Pinned, then edited\n' >"$stale/CLAUDE.md"
printf '{"files": {"CLAUDE.md": {"resolution": {"kind": "keep-local", "local_sha256": "%064d"}}}}\n' 0 \
  >"$stale/.tools/agent-state/project-knowledge.json"
need_contains "$(generate "$KIT_V1" "$stale")" "CLAUDE.md does not import AGENTS.md" "a stale-pinned CLAUDE.md is reported"
[[ "$(cat "$stale/CLAUDE.md")" == "# Pinned, then edited" ]] || fail "a stale-pinned CLAUDE.md must stay as it is"
# Damaged project knowledge may hold a pin: the file stays as it is.
damaged="$TMP_ROOT/damaged-knowledge-claude-md"
mkdir -p "$damaged/.tools/agent-state"
printf '# Ours\n' >"$damaged/CLAUDE.md"
for knowledge in '{"files": {' '{}' '{"files": {}}'; do
  printf '%s' "$knowledge" >"$damaged/.tools/agent-state/project-knowledge.json"
  need_contains "$(generate "$KIT_V1" "$damaged")" "CLAUDE.md does not import AGENTS.md" "CLAUDE.md beside damaged knowledge is reported"
  [[ "$(cat "$damaged/CLAUDE.md")" == "# Ours" ]] || fail "CLAUDE.md beside damaged knowledge ($knowledge) must stay as it is"
done
# A linked settings file is never merged: the link and its target stay.
linkset="$TMP_ROOT/linked-settings"
mkdir -p "$linkset/.claude"
printf '{"permissions": {"allow": ["Bash(ls)"]}}\n' >"$linkset/my-settings.json"
ln -s ../my-settings.json "$linkset/$SETTINGS_REL"
generate "$KIT_V1" "$linkset" >/dev/null
[[ -L "$linkset/$SETTINGS_REL" && "$(cat "$linkset/my-settings.json")" == '{"permissions": {"allow": ["Bash(ls)"]}}' ]] ||
  fail "a linked settings file must stay a link to an unchanged file"
ls "$linkset/$SETTINGS_REL".generated.* >/dev/null 2>&1 || fail "a linked settings file gets a candidate beside it"
# The preview names the change: a kit CLAUDE.md without the import is a merge.
plainmd="$TMP_ROOT/plain-claude-md"
mkdir -p "$plainmd"
generate "$KIT_V1" "$plainmd" >/dev/null
python3 -B - "$plainmd/CLAUDE.md" <<'PY'
import sys
path = sys.argv[1]
lines = open(path, encoding="utf-8").read().splitlines(keepends=True)
open(path, "w", encoding="utf-8").write("".join(line for line in lines if line.strip() != "@AGENTS.md"))
PY
settings_plan_rel() { # target rel action
  local plan
  plan="$(bash "$KIT_V1/bootstrap-multi-agent-project.sh" --target "$1" --upgrade-plan --json)"
  python3 - "$plan" "$2" "$3" <<'PY' || fail "$2 in $1 must be planned as $3: $plan"
import json, sys
item = {entry["path"]: entry for entry in json.loads(sys.argv[1])["files"]}[sys.argv[2]]
assert item["action"] == sys.argv[3], item
PY
}
settings_plan_rel "$plainmd" CLAUDE.md merge
# A project's own CLAUDE.md beside the kit's (a conflict) still gains the
# import: the plan flags the write so the runner counts it.
ownplan="$TMP_ROOT/own-plan-claude-md"
mkdir -p "$ownplan"
printf '# Ours\n' >"$ownplan/CLAUDE.md"
plan="$(bash "$KIT_V1/bootstrap-multi-agent-project.sh" --target "$ownplan" --upgrade-plan --json)"
python3 - "$plan" <<'PY' || fail "an own CLAUDE.md must be flagged as gaining the import: $plan"
import json, sys
item = {entry["path"]: entry for entry in json.loads(sys.argv[1])["files"]}["CLAUDE.md"]
assert item.get("adds_import") is True, item
PY
[[ "$(cat "$ownplan/CLAUDE.md")" == "# Ours" ]] || fail "a preview must not add the import"
# The plan lists the import even when the preview cannot write it (here its
# temporary file fails), so the gate still sees the real run's write.
noimport="$TMP_ROOT/no-import-temp-bin"
mkdir -p "$noimport"
cat >"$noimport/mktemp" <<EOF
#!/bin/sh
case "\$*" in *CLAUDE.md.tmp.*) exit 1 ;; esac
exec "$(command -v mktemp)" "\$@"
EOF
chmod +x "$noimport/mktemp"
plan="$(PATH="$noimport:$PATH" bash "$KIT_V1/bootstrap-multi-agent-project.sh" --target "$ownplan" --upgrade-plan --json)"
python3 - "$plan" <<'PY' || fail "a preview whose import write fails must still flag the import: $plan"
import json, sys
item = {entry["path"]: entry for entry in json.loads(sys.argv[1])["files"]}["CLAUDE.md"]
assert item.get("adds_import") is True, item
PY
# A temporary file that cannot be created stops the run with its reason.
notemp="$TMP_ROOT/no-temp-bin"
mkdir -p "$notemp" "$TMP_ROOT/no-temp-target"
cat >"$notemp/mktemp" <<EOF
#!/bin/sh
case "\$*" in *.tmp.XXXXXX) exit 1 ;; esac
exec "$(command -v mktemp)" "\$@"
EOF
chmod +x "$notemp/mktemp"
RC=0
notemp_out="$(PATH="$notemp:$PATH" bash "$KIT_V1/bootstrap-multi-agent-project.sh" --target "$TMP_ROOT/no-temp-target" 2>&1)" || RC=$?
[[ "$RC" -eq 1 && "$notemp_out" == *"ERROR: cannot create a temporary file beside"* && "$notemp_out" != *"command not found"* ]] ||
  fail "a failed temporary file must stop the run with its reason: rc=$RC $(tail -n 3 <<<"$notemp_out")"

# The local-only ignore block follows the kit: a stale block in the exclude
# file is refreshed in place (lines around it untouched, a current block is
# not rewritten); a stale block in the tracked .gitignore stays as it is while
# the exclude file gains the current block, unless --ignore-target gitignore
# --force asks for the refresh.
drop_kit_line() {
  python3 -B - "$1" <<'PY'
import sys
path = sys.argv[1]
lines = open(path, encoding="utf-8").read().splitlines(keepends=True)
out = [line for line in lines if not line.rstrip("\n").endswith("scripts/harness-kit.sh")]
assert len(out) == len(lines) - 1, "expected one scripts/harness-kit.sh entry"
open(path, "w", encoding="utf-8").write("".join(out))
PY
}
exclude_of() {
  local path
  path="$(git -C "$1" rev-parse --git-path info/exclude)"
  case "$path" in /*) printf '%s\n' "$path" ;; *) printf '%s/%s\n' "$1" "$path" ;; esac
}
ignore_repo="$TMP_ROOT/ignore-repo"
mkdir -p "$ignore_repo/apps/a"
git -C "$ignore_repo" init -q
exclude="$(exclude_of "$ignore_repo")"
for ignore_target in "$ignore_repo" "$ignore_repo/apps/a"; do
  generate "$KIT_V1" "$ignore_target" >/dev/null
done
cp "$exclude" "$TMP_ROOT/exclude-current"
printf 'user-before\n' > "$TMP_ROOT/exclude-stale"
cat "$exclude" >> "$TMP_ROOT/exclude-stale"
printf 'user-after\n' >> "$TMP_ROOT/exclude-stale"
cp "$TMP_ROOT/exclude-stale" "$exclude"
python3 -B - "$exclude" <<'PY'
import sys
path = sys.argv[1]
lines = open(path, encoding="utf-8").read().splitlines(keepends=True)
out = [line for line in lines if not line.rstrip("\n").endswith("scripts/harness-kit.sh")]
assert len(out) == len(lines) - 2, "expected the entry in both blocks"
open(path, "w", encoding="utf-8").write("".join(out))
PY
for ignore_target in "$ignore_repo" "$ignore_repo/apps/a"; do
  generate "$KIT_V1" "$ignore_target" >/dev/null
done
cmp -s "$exclude" "$TMP_ROOT/exclude-stale" || fail "stale exclude blocks must be refreshed in place: $(diff "$TMP_ROOT/exclude-stale" "$exclude")"
for ignore_target in "$ignore_repo" "$ignore_repo/apps/a"; do
  generate "$KIT_V1" "$ignore_target" >/dev/null
done
cmp -s "$exclude" "$TMP_ROOT/exclude-stale" || fail "a current exclude block must not be rewritten"

gitignored="$TMP_ROOT/gitignored"
mkdir -p "$gitignored"
git -C "$gitignored" init -q
git -C "$gitignored" config user.email t@example.invalid
git -C "$gitignored" config user.name t
printf 'node_modules/\n' > "$gitignored/.gitignore"
generate "$KIT_V1" "$gitignored" --ignore-target gitignore --force --no-backup >/dev/null
drop_kit_line "$gitignored/.gitignore"
git -C "$gitignored" add .gitignore
git -C "$gitignored" commit -q -m seed
printf '#!/bin/sh\n' > "$gitignored/scripts/harness-kit.sh"
need_contains "$(git -C "$gitignored" status --porcelain -uall)" "scripts/harness-kit.sh" "fixture: the stale block misses the new kit file"
cp "$gitignored/.gitignore" "$TMP_ROOT/gitignore-stale"
generate "$KIT_V1" "$gitignored" >/dev/null
cmp -s "$gitignored/.gitignore" "$TMP_ROOT/gitignore-stale" || fail "a stale tracked .gitignore block must not be rewritten implicitly"
grep -Fxq 'scripts/harness-kit.sh' "$(exclude_of "$gitignored")" || fail "the exclude file must gain the current block"
[[ -z "$(git -C "$gitignored" status --porcelain -uall)" ]] || fail "harness files must stay ignored: $(git -C "$gitignored" status --porcelain -uall)"
generate "$KIT_V1" "$gitignored" --ignore-target gitignore --force >/dev/null
grep -Fxq 'scripts/harness-kit.sh' "$gitignored/.gitignore" || fail "--ignore-target gitignore --force must refresh the .gitignore block"
need_contains "$(head -n1 "$gitignored/.gitignore")" "node_modules/" "the refresh keeps the user's lines"
[[ -n "$(find "$gitignored" -maxdepth 1 -name '.gitignore.bak.*' -print -quit)" ]] || fail "the .gitignore refresh keeps a backup"

# Two calls under one stamp (an apply run, then --apply-candidates --only for
# a take-kit) share one journal: the first pre-image of every file wins, so
# --rollback restores the content from before the first call.
STAMP_S=20990103-040506
shared="$TMP_ROOT/shared-stamp"
mkdir -p "$shared"
generate "$KIT_V1" "$shared" >/dev/null
printf 'Local note.\n%s\n' "$(cat "$shared/$MERGE_REL")" > "$shared/$MERGE_REL"
printf '\nLocal generic.\n' >> "$shared/$CONFLICT_REL"
cp "$shared/$MERGE_REL" "$TMP_ROOT/shared-merge-local"
cp "$shared/$CONFLICT_REL" "$TMP_ROOT/shared-conflict-local"
AGENT_BOOTSTRAP_STAMP="$STAMP_S" generate "$KIT_V2" "$shared" >/dev/null
need_contains "$(cat "$shared/$MERGE_REL")" "Kit v2 note." "fixture: the first call merges"
[[ -f "$shared/$CONFLICT_REL.generated.$STAMP_S" ]] || fail "fixture: the first call writes a conflict candidate"
cp "$KIT_V2/templates/base/README.md" "$shared/$MERGE_REL.generated.$STAMP_S"
AGENT_BOOTSTRAP_STAMP="$STAMP_S" bash "$KIT_V2/bootstrap-multi-agent-project.sh" --target "$shared" --apply-candidates \
  --only "$MERGE_REL" --only "$CONFLICT_REL" >/dev/null
cmp -s "$shared/$MERGE_REL.bak.$STAMP_S" "$TMP_ROOT/shared-merge-local" || fail "the first backup under a stamp must win"
shared_rollback="$(bash "$KIT_V2/bootstrap-multi-agent-project.sh" --target "$shared" --rollback "$STAMP_S" 2>&1)" ||
  fail "rollback of a two-call stamp must succeed: $shared_rollback"
cmp -s "$shared/$MERGE_REL" "$TMP_ROOT/shared-merge-local" || fail "rollback must restore the pre-run merged file: $shared_rollback"
cmp -s "$shared/$CONFLICT_REL" "$TMP_ROOT/shared-conflict-local" || fail "rollback must restore the pre-run conflicting file: $shared_rollback"

printf 'upgrade-merge-test: ok\n'
