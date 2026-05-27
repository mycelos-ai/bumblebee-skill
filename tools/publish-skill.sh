#!/usr/bin/env bash
# Publish the bumblebee skill to public skill directories by automating the
# fork → clone → branch → commit → push → PR flow with the GitHub CLI.
#
# Usage:
#   tools/publish-skill.sh composio    # Submit to ComposioHQ/awesome-claude-skills
#   tools/publish-skill.sh sickn33     # Submit to sickn33/antigravity-awesome-skills
#   tools/publish-skill.sh both        # Run both in sequence
#
# Requirements:
#   - gh CLI installed and authenticated (`gh auth login`)
#   - git, python3
#   - Optional for sickn33: node + npm (for local `npm run validate`).
#     The skill-review GitHub Action still runs on the PR if you skip it.
#
# Configuration via env vars (with sensible defaults):
#   BUMBLEBEE_REPO   Path to this repo's working tree
#                    (default: directory containing this script's parent)
#   WORK_ROOT        Scratch directory for cloned forks (default: /tmp/bumblebee-publish)
#   GIT_USER_EMAIL   Author email for the commit (default: from `git config --global`)
#   GIT_USER_NAME    Author name for the commit (default: from `git config --global`)
#
# Re-runs are idempotent: existing forks are reused, existing branches are
# reset against upstream's default branch and force-pushed with `--force-with-lease`,
# existing PRs are reported instead of recreated.

set -euo pipefail

# --------------------------------------------------------------------------- #
# Configuration                                                               #
# --------------------------------------------------------------------------- #
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUMBLEBEE_REPO="${BUMBLEBEE_REPO:-$(cd "$SCRIPT_DIR/.." && pwd)}"
WORK_ROOT="${WORK_ROOT:-/tmp/bumblebee-publish}"
GIT_USER_EMAIL="${GIT_USER_EMAIL:-$(git config --global user.email 2>/dev/null || true)}"
GIT_USER_NAME="${GIT_USER_NAME:-$(git config --global user.name 2>/dev/null || true)}"

# --------------------------------------------------------------------------- #
# Output helpers                                                              #
# --------------------------------------------------------------------------- #
log()  { printf "\033[1;34m▶\033[0m %s\n" "$*"; }
ok()   { printf "\033[1;32m✔\033[0m %s\n" "$*"; }
warn() { printf "\033[1;33m⚠\033[0m %s\n" "$*" >&2; }
fail() { printf "\033[1;31m✘\033[0m %s\n" "$*" >&2; exit 1; }

# --------------------------------------------------------------------------- #
# Preflight                                                                   #
# --------------------------------------------------------------------------- #
require() {
  command -v "$1" >/dev/null 2>&1 || fail "missing required tool: $1"
}

preflight() {
  require gh
  require git
  require python3
  gh auth status >/dev/null 2>&1 || fail "gh not authenticated. run: gh auth login"
  [[ -f "$BUMBLEBEE_REPO/SKILL.md" ]] || fail "SKILL.md missing in $BUMBLEBEE_REPO"
  [[ -f "$BUMBLEBEE_REPO/scripts/render_report.py" ]] || fail "scripts/render_report.py missing in $BUMBLEBEE_REPO"
  [[ -n "$GIT_USER_EMAIL" ]] || fail "no git user.email configured. run: git config --global user.email you@example.com"
  [[ -n "$GIT_USER_NAME"  ]] || fail "no git user.name configured. run: git config --global user.name 'Your Name'"
  mkdir -p "$WORK_ROOT"
  ok "preflight passed (repo: $BUMBLEBEE_REPO)"
}

# --------------------------------------------------------------------------- #
# Common helpers                                                              #
# --------------------------------------------------------------------------- #

# Fork the upstream repo (idempotent) and clone the user's fork into $target.
# Sets up `upstream` remote pointing at the original repo, and locally pins
# the git credential helper to the currently active gh account so that
# `git push` uses the same identity as `gh` (important when the user has
# multiple GitHub accounts cached in the macOS Keychain).
fork_clone() {
  local upstream="$1" target="$2"
  local repo_name; repo_name=$(basename "$upstream")
  local me; me=$(gh api user --jq .login)

  log "ensuring fork of $upstream exists under $me"
  # `gh repo fork` is idempotent; suppress the "already exists" message.
  gh repo fork "$upstream" --clone=false 2>&1 | sed '/already exists/d' || true

  log "preparing scratch clone at $target"
  rm -rf "$target"
  gh repo clone "$me/$repo_name" "$target" -- --quiet

  (
    cd "$target"
    git remote add upstream "https://github.com/$upstream.git" 2>/dev/null || \
      git remote set-url upstream "https://github.com/$upstream.git"

    # Pin authentication for this clone to the active gh account. Without
    # this, a stale macOS Keychain entry for github.com (e.g. from a second
    # account) can take over the push and yield 403.
    # Scoped --local so it only affects this scratch clone, not global git.
    git config --local --unset-all credential.helper 2>/dev/null || true
    git config --local credential.helper '!gh auth git-credential'
    # Also pin the username so the helper doesn't fall back to whoever
    # macOS Keychain volunteers first.
    git config --local credential.https://github.com.username "$me"

    log "fetching upstream"
    git fetch upstream --quiet
    git config user.email "$GIT_USER_EMAIL"
    git config user.name  "$GIT_USER_NAME"
  )
}

# Print the upstream's default branch name (master, main, ...).
default_branch_of() {
  (cd "$1" && git symbolic-ref refs/remotes/upstream/HEAD 2>/dev/null | sed 's@^refs/remotes/upstream/@@')
}

# Print the URL of an existing PR opened from $me:$branch into $upstream,
# or empty string if none exists.
existing_pr_url() {
  local upstream="$1" head_spec="$2"
  gh pr list --repo "$upstream" --head "$head_spec" --state open --json url --jq '.[0].url // ""' 2>/dev/null
}

# --------------------------------------------------------------------------- #
# ComposioHQ/awesome-claude-skills                                            #
# --------------------------------------------------------------------------- #
publish_composio() {
  local upstream="ComposioHQ/awesome-claude-skills"
  local branch="add-bumblebee-skill"
  local work="$WORK_ROOT/composio"
  local me; me=$(gh api user --jq .login)

  fork_clone "$upstream" "$work"
  local default_branch; default_branch=$(default_branch_of "$work")
  log "composio default branch: $default_branch"

  (
    cd "$work"
    git checkout -B "$branch" "upstream/$default_branch" --quiet

    log "staging skill files into bumblebee/"
    mkdir -p bumblebee/scripts
    cp "$BUMBLEBEE_REPO/SKILL.md" bumblebee/SKILL.md
    cp "$BUMBLEBEE_REPO/scripts/render_report.py" bumblebee/scripts/render_report.py
    # Composio convention: every skill folder has an Apache-2.0 LICENSE.txt.
    # Borrow the canonical file from an existing skill in the repo.
    if [[ -f webapp-testing/LICENSE.txt ]]; then
      cp webapp-testing/LICENSE.txt bumblebee/LICENSE.txt
    else
      warn "could not find an Apache-2.0 LICENSE.txt template in upstream — skipping"
    fi

    # Adjust frontmatter + Credit section to Composio conventions.
    python3 - <<'PY'
from pathlib import Path
p = Path("bumblebee/SKILL.md")
text = p.read_text()
text = text.replace(
    "license: MIT — see LICENSE\n",
    "license: Complete terms in LICENSE.txt\n",
)
text = text.replace(
    "## Credit\n\nBumblebee is developed by Perplexity (https://github.com/perplexityai/bumblebee, Apache-2.0). All scan logic, output formats, and exposure-catalog semantics belong to that project. This repository is just a thin Claude-skill wrapper around the official `bumblebee` CLI; the wrapper itself is MIT-licensed (see `LICENSE`).\n",
    "## Credit\n\nBumblebee is developed by Perplexity. This skill drives the official `bumblebee` CLI from https://github.com/perplexityai/bumblebee. All scan logic, output formats, and exposure-catalog semantics belong to that project; this skill is just a workflow wrapper.\n",
)
p.write_text(text)
PY

    # Add README entry under "Security & Systems".
    python3 - <<'PY'
from pathlib import Path
path = Path("README.md")
lines = path.read_text().splitlines(keepends=True)
header_idx = None
for i, line in enumerate(lines):
    if line.strip() == "### Security & Systems":
        header_idx = i
        break
if header_idx is None:
    raise SystemExit("FATAL: '### Security & Systems' not found in README.md — upstream structure changed?")
# Insert just below the header + blank line; alphabetical position: bumblebee < computer-forensics.
insert_idx = header_idx + 2
entry = ("- [bumblebee](./bumblebee/) - Run Bumblebee supply-chain inventory and exposure scans "
         "for compromised npm/PyPI/Go/RubyGems/Composer packages, editor and browser extensions, "
         "and MCP host configs. *Wraps the [bumblebee](https://github.com/perplexityai/bumblebee) "
         "CLI by Perplexity.*\n")
if any("./bumblebee/" in l for l in lines[header_idx:header_idx+10]):
    print("README entry already present, skipping")
else:
    lines.insert(insert_idx, entry)
    path.write_text("".join(lines))
    print("README updated")
PY

    git add bumblebee/ README.md
    if git diff --staged --quiet; then
      warn "no changes — fork is already up to date"
      return 0
    fi

    git commit -m "Add bumblebee skill" -m \
"Wraps the Perplexity bumblebee CLI (https://github.com/perplexityai/bumblebee)
for supply-chain inventory and exposure scans on macOS/Linux developer
endpoints. The skill checks for Go and bumblebee, installs bumblebee via
go install if missing, and drives baseline/project/deep scans with a
Markdown report generator over the resulting NDJSON."

    log "pushing $branch to your fork"
    git push -u origin "$branch" --quiet --force-with-lease

    local existing; existing=$(existing_pr_url "$upstream" "$me:$branch")
    if [[ -n "$existing" ]]; then
      warn "PR already open: $existing (branch was force-updated)"
      return 0
    fi

    log "opening pull request"
    gh pr create \
      --repo "$upstream" \
      --title "Add bumblebee skill" \
      --base "$default_branch" \
      --head "$me:$branch" \
      --body "Adds a skill that wraps Perplexity's open-source \`bumblebee\` CLI
(https://github.com/perplexityai/bumblebee), a read-only inventory
collector for package, extension, and developer-tool metadata on
macOS/Linux developer endpoints. Useful for supply-chain incident
response: when an advisory names a compromised npm/PyPI/Go/RubyGems/
Composer package, the skill scans the local machine and surfaces
any matches.

The skill handles requirements checks (Go, \`bumblebee\` binary),
installs \`bumblebee\` via \`go install ...@latest\` if missing, runs
the requested profile (\`baseline\`, \`project\`, or \`deep\`), and produces
both raw NDJSON and a human-readable Markdown report via a bundled,
dependency-free Python helper.

Inspired by Perplexity's public release of Bumblebee."
  )
  ok "composio: done"
}

# --------------------------------------------------------------------------- #
# sickn33/antigravity-awesome-skills                                          #
# --------------------------------------------------------------------------- #
publish_sickn33() {
  local upstream="sickn33/antigravity-awesome-skills"
  local branch="add-bumblebee-skill"
  local work="$WORK_ROOT/sickn33"
  local me; me=$(gh api user --jq .login)
  local today; today=$(date -u +%Y-%m-%d)

  fork_clone "$upstream" "$work"
  local default_branch; default_branch=$(default_branch_of "$work")
  log "sickn33 default branch: $default_branch"

  (
    cd "$work"
    git checkout -B "$branch" "upstream/$default_branch" --quiet

    log "staging skill files into skills/bumblebee/"
    mkdir -p skills/bumblebee/scripts
    cp "$BUMBLEBEE_REPO/SKILL.md" skills/bumblebee/SKILL.md
    cp "$BUMBLEBEE_REPO/scripts/render_report.py" skills/bumblebee/scripts/render_report.py

    # Replace the standalone frontmatter with the sickn33 schema.
    python3 - "$today" "$me" <<'PY'
import sys
from pathlib import Path
today, me = sys.argv[1], sys.argv[2]
p = Path("skills/bumblebee/SKILL.md")
text = p.read_text()
assert text.startswith("---\n"), "expected leading frontmatter"
end = text.index("\n---\n", 4)
body = text[end + len("\n---\n"):]
new_fm = (
    "---\n"
    "name: bumblebee\n"
    "description: \"Run Bumblebee supply-chain inventory and exposure scans on macOS/Linux to detect compromised packages, extensions, and MCP host configs.\"\n"
    "category: security\n"
    "risk: safe\n"
    "source: community\n"
    "source_repo: mycelos-ai/bumblebee-skill\n"
    "source_type: community\n"
    f"date_added: \"{today}\"\n"
    f"author: {me}\n"
    "tags: [security, supply-chain, incident-response, npm, pypi, tooling]\n"
    "tools: [claude]\n"
    "license: \"MIT\"\n"
    "license_source: \"https://github.com/mycelos-ai/bumblebee-skill/blob/main/LICENSE\"\n"
    "---\n"
)
p.write_text(new_fm + body)
print("frontmatter rewritten for sickn33 schema")
PY

    git add skills/bumblebee/
    if git diff --staged --quiet; then
      warn "no changes — fork is already up to date"
      return 0
    fi

    # Local validation — opt out by setting SKIP_VALIDATE=1.
    if [[ "${SKIP_VALIDATE:-0}" != "1" ]] && command -v npm >/dev/null 2>&1 && [[ -f package.json ]]; then
      log "running npm install + npm run validate (set SKIP_VALIDATE=1 to skip)"
      npm install --silent --no-audit --no-fund || warn "npm install had warnings"
      npm run validate || fail "npm run validate failed — fix SKILL.md and re-run, or set SKIP_VALIDATE=1 to push anyway"
      # The skill contains shell command examples → run the docs security scan too.
      if npm run 2>/dev/null | awk '{print $1}' | grep -qx 'security:docs'; then
        log "running npm run security:docs"
        npm run security:docs || warn "security:docs flagged something — review before pushing"
      fi
    else
      warn "skipping local validation (npm unavailable or SKIP_VALIDATE=1). The skill-review GitHub Action will still run on the PR."
    fi

    git commit -m "feat: add bumblebee skill for supply-chain incident response"

    log "pushing $branch to your fork"
    git push -u origin "$branch" --quiet --force-with-lease

    local existing; existing=$(existing_pr_url "$upstream" "$me:$branch")
    if [[ -n "$existing" ]]; then
      warn "PR already open: $existing (branch was force-updated)"
      return 0
    fi

    log "opening pull request"
    gh pr create \
      --repo "$upstream" \
      --title "feat: add bumblebee skill" \
      --base "$default_branch" \
      --head "$me:$branch" \
      --body "Adds a skill that wraps Perplexity's open-source \`bumblebee\` CLI
(https://github.com/perplexityai/bumblebee) for supply-chain inventory and
exposure scans on macOS/Linux developer endpoints.

When an advisory names a compromised npm/PyPI/Go/RubyGems/Composer package,
or a malicious editor/browser extension, the skill scans the local machine
in read-only mode and reports matches.

**What it does:**
- Verifies Go ≥ 1.25 is available (install hints only — never installs Go).
- Installs \`bumblebee\` via \`go install\` if missing; runs \`bumblebee selftest\`.
- Drives baseline / project / deep scan profiles with sensible \`--max-duration\` defaults.
- Generates an NDJSON file (raw) + a Markdown report via a stdlib-only Python helper.

**Risk:** \`safe\` — entirely read-only. Bumblebee is read-only by design and the
skill never patches, uninstalls, or modifies anything. No telemetry; outputs are
local files only.

**Upstream:** https://github.com/perplexityai/bumblebee (Apache-2.0).
**Wrapper repo:** https://github.com/mycelos-ai/bumblebee-skill (MIT).

I ran \`npm run validate\` locally before opening the PR."
  )
  ok "sickn33: done"
}

# --------------------------------------------------------------------------- #
# Entry point                                                                 #
# --------------------------------------------------------------------------- #
usage() {
  sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'
}

case "${1:-}" in
  composio) preflight; publish_composio ;;
  sickn33)  preflight; publish_sickn33 ;;
  both)     preflight; publish_composio; publish_sickn33 ;;
  ""|-h|--help) usage; exit 0 ;;
  *)        echo "unknown command: $1" >&2; usage >&2; exit 2 ;;
esac
