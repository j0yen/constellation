#!/usr/bin/env bash
# summa-commit.sh — auto-commit the ~/Notes vault (summa schema)
# node-local: runs only on the machine that holds the vault (carbon)
# Never force-pushes; push is guarded behind a remote-exists check.
set -euo pipefail

NOTES_DIR="${HOME}/Notes"
GIT="git -C ${NOTES_DIR}"

# ---- 1. Guard: vault must be a git repo ----------------------------------------
if ! ${GIT} rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    echo "summa-commit: ${NOTES_DIR} is not a git repo — skipping (run PRD-summa-schema first)"
    exit 0
fi

# ---- 2. Guard: node eligibility -------------------------------------------------
if command -v wm-node >/dev/null 2>&1; then
    if ! wm-node should-run summa-commit >/dev/null 2>&1; then
        echo "summa-commit: wm-node says not this node's job — skipping"
        exit 0
    fi
fi

# (A1296 r2) git's own pull/push output names the remote ("To <url>", "unable to access '<url>'");
# every line it prints goes through this filter so no URL (and no credential part) reaches the journal.
redact() { sed -E 's#(https?|ssh|git|file)://[^ '"'"'"]+#<url>#g; s#[A-Za-z0-9._-]+@[A-Za-z0-9.-]+:[^ '"'"'"]+#<url>#g; s#(/[^ '"'"'"]+)+\.git/?#<url>#g; s#(resolve host:) [^ ]+#\1 <host>#g'; }

# ---- 2b. (A1296 G6) one writer at a time, and only on an attached branch ----------
# The shared writer lock comes before any repository change; then the shared gate: another
# writer's merge/rebase/cherry-pick in progress (a commit now would conclude it) or Obsidian in
# exclusive mode means this run does nothing and the next one delivers.
exec 9>"${NOTES_DIR}/.git/wm-sync.lock"
flock -w 60 9 || { echo "summa-commit: another writer holds the lock - skipping"; exit 0; }

# >>> A1296 notes-writer-gate (generated from plan/proposals/gate/notes-writer-gate.sh by gate/generate.sh; edit there)
# The one coordination boundary every git writer of a Notes checkout applies AFTER taking
# .git/wm-sync.lock and BEFORE any other repository command.
# wm_gate_state <repo>: the first in-progress git operation found, empty when none. A commit, pull
# or merge during one would finish or corrupt another writer's operation, so writers refuse.
wm_gate_state() {
  local s
  for s in MERGE_HEAD rebase-merge rebase-apply CHERRY_PICK_HEAD REVERT_HEAD sequencer BISECT_LOG; do
    if [ -e "$1/.git/$s" ]; then echo "$s"; return 0; fi
  done
  return 0
}
# wm_gate_obsidian_mode <instance>: exclusive | concurrent | unset. The mode file is written only by
# the recovery runbook (J1) from Joe's recorded D4; no file, or any other content, is "unset" and
# every writer behaves as it did before A1296 (no default is applied).
wm_gate_obsidian_mode() {
  local m
  m="$(head -n1 "${MEMORY_SYNC_OBSIDIAN_MODE_FILE:-$HOME/.config/wintermute-memory-sync/$1-obsidian-mode}" 2>/dev/null || true)"
  case "$m" in exclusive|concurrent) echo "$m" ;; *) echo unset ;; esac
}
# wm_gate_obsidian_running: a process whose executable or comm is named obsidian (snap, deb, AppImage
# and flatpak installs all run one; MEMORY_SYNC_OBSIDIAN_PROC overrides the name). Command-line
# text never counts, so a shell or grep that mentions the word is not Obsidian.
wm_gate_obsidian_running() {
  local n="${MEMORY_SYNC_OBSIDIAN_PROC:-obsidian}" d e
  for d in /proc/[0-9]*; do
    e="$(readlink "$d/exe" 2>/dev/null)" || continue
    e="${e% (deleted)}"
    [ "${e##*/}" = "$n" ] && return 0
  done
  pgrep -x -- "$n" >/dev/null 2>&1
}
# wm_gate_defer <instance>: prints the reason and succeeds when this run must not touch the checkout
# (exclusive mode while Obsidian runs); fails otherwise.
wm_gate_defer() {
  if [ "$(wm_gate_obsidian_mode "$1")" = exclusive ] && wm_gate_obsidian_running; then
    echo "obsidian running (mode exclusive)"
    return 0
  fi
  return 1
}
# <<< A1296 notes-writer-gate

busy="$(wm_gate_state "${NOTES_DIR}")"
if [ -n "${busy}" ]; then echo "summa-commit: ${busy} present (another writer's operation) - skipping"; exit 0; fi
if why="$(wm_gate_defer notes)"; then echo "summa-commit: deferred: ${why}"; exit 0; fi
if ! ${GIT} symbolic-ref -q HEAD >/dev/null; then
    echo "summa-commit: HEAD is detached - refusing to commit" >&2
    exit 1
fi
# (A1296 r4) with a remote, the branch must track an upstream: without one the commit below could never be
# integrated or pushed (pull fails), so refuse before committing. A vault with no remote keeps local commits.
if ${GIT} remote get-url origin >/dev/null 2>&1 && ! ${GIT} rev-parse -q --verify '@{upstream}' >/dev/null 2>&1; then
    echo "summa-commit: the branch has no upstream - refusing to commit" >&2
    exit 1
fi

# ---- 3. Check for changes -------------------------------------------------------
changed=$(${GIT} status --porcelain | wc -l)
if [[ "${changed}" -eq 0 ]]; then
    echo "summa-commit: tree clean, nothing to commit"
    exit 0
fi

# ---- 4. Count ingests and answers from log.md since last commit -----------------
LOG_FILE="${NOTES_DIR}/log.md"
ingests=0
answers=0

if [[ -f "${LOG_FILE}" ]]; then
    # Get ISO timestamp of last commit (empty string if no commits yet)
    last_commit_ts=$(${GIT} log --format="%aI" -1 2>/dev/null || true)

    if [[ -n "${last_commit_ts}" ]]; then
        # Extract lines added after last commit timestamp by using git diff
        # Count lines in log.md that were added since last commit
        new_log_lines=$(${GIT} diff HEAD -- log.md 2>/dev/null | grep '^+' | grep -v '^+++' || true)
        ingests=$(echo "${new_log_lines}" | grep -ci 'ingest\|ingested\|added\|import' || true)
        answers=$(echo "${new_log_lines}" | grep -ci 'ask\|answer\|query\|question' || true)
    else
        # First commit — count all entries in log.md
        ingests=$(grep -ci 'ingest\|ingested\|added\|import' "${LOG_FILE}" 2>/dev/null || true)
        answers=$(grep -ci 'ask\|answer\|query\|question' "${LOG_FILE}" 2>/dev/null || true)
    fi
fi

# ---- 5. Stage and commit --------------------------------------------------------
${GIT} add -A
# (A1296 G4, r3) a .CONFLICT sidecar is a note for a human, never sync content: the memory-sync CLI
# leaves it untracked, and this writer must too, or the sidecar itself conflicts on the next pull.
${GIT} reset -q -- ':(glob)**/*.CONFLICT'
if ${GIT} diff --cached --quiet; then
    echo "summa-commit: only .CONFLICT sidecars changed - nothing to commit"
    exit 0
fi

commit_msg="summa: ${changed} files changed (${ingests} ingests, ${answers} answers)"

${GIT} \
    -c user.name="Joe Yen" \
    -c user.email="jyen.tech@gmail.com" \
    commit -m "${commit_msg}"

echo "summa-commit: committed — ${commit_msg}"

# ---- 6. Push if remote exists ---------------------------------------------------
if remote_url=$(${GIT} remote get-url origin 2>/dev/null); then
    # Other nodes now pull/push this same vault too (summa-vault-sync.sh
    # fleet-wide), so rebase onto whatever they landed before pushing our
    # own commit, rather than risking a bare `push` rejection.
    # (A1296 G6) fast-forward only: a rebase here can stop mid-way and detach HEAD; a diverged
    # branch is left for the memory-sync unit, which integrates and pushes on its next run.
    echo "summa-commit: pulling --ff-only before push"
    ${GIT} pull --ff-only --quiet 2>&1 | redact || { echo "summa-commit: not a fast-forward; leaving the commit for memory-sync" >&2; exit 0; }
    # (A1296 r2) the remote URL is never printed: journals are read widely.
    echo "summa-commit: pushing to origin"
    ${GIT} push 2>&1 | redact
    echo "summa-commit: push complete"
else
    echo "summa-commit: no remote configured — local commit only"
fi
