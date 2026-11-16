#!/usr/bin/env bash
#
# Helium quarantine automation, called by .github/workflows/update.yml.
#
#   helium.sh propose    open the quarantine PR for the next release (or re-pin it)
#   helium.sh release    squash-merge quarantine PRs whose window has elapsed
#
# Quarantine policy
# -----------------
# A release is never merged straight into `main`:
#
#   1. `propose` opens a PR on `helium-update/<version>` that bumps helium.nix
#      and verifies the build.
#   2. The PR sits for QUARANTINE_DAYS days, counted from the latest of upstream
#      `published_at`, the release asset's `updated_at` and the PR's creation
#      time, so a re-uploaded asset restarts the window.
#   3. `release` squash-merges the PR once the window has elapsed.
#
# Closing a quarantine PR without merging it permanently blocks that exact
# version: it is never re-proposed, only a later upstream release gets a new PR.
#
# Trust model (all of it fails closed)
# ------------------------------------
# Identity is taken from the GitHub *account* (`author.login` / `user.login`),
# never from git commit metadata, so spoofing an author name or email in the
# commit passes nothing. Only PRs opened by this workflow qualify: same-repo
# head branch and authored by BOT_LOGIN, because a fork PR can carry an arbitrary
# head branch name. Identity is only a first gate; `verify_pr` re-checks the
# content before merging, since merged helium.nix is *evaluated* by users.
set -euo pipefail

UPSTREAM=${UPSTREAM:-imputnet/helium-linux}
QUARANTINE_DAYS=${QUARANTINE_DAYS:-7}
BRANCH_PREFIX=${BRANCH_PREFIX:-helium-update/}

BOT_LOGIN=${BOT_LOGIN:-github-actions[bot]}
PROPOSE_VERSION=${PROPOSE_VERSION:-}
SKIP_QUARANTINE=${SKIP_QUARANTINE:-false}
GITHUB_STEP_SUMMARY=${GITHUB_STEP_SUMMARY:-/dev/null}
NIX_FILE=helium.nix
DAY=86400

: "${GITHUB_REPOSITORY:?GITHUB_REPOSITORY must be set}"
: "${GH_TOKEN:?GH_TOKEN must be set}"

cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.."

WORK_DIR=$(mktemp -d)
trap 'rm -rf "$WORK_DIR"' EXIT
RELEASES_JSON=$WORK_DIR/releases.json
PR_BODY_FILE=$WORK_DIR/pr-body.md

BOT_PR_FIELDS='number,headRefName,baseRefName,createdAt,headRefOid,author,isCrossRepository,title,mergedAt'
# The head branch must live in this repository (a fork PR can carry an arbitrary
# head branch name), the PR must be authored by the token's bot account, and it
# must target `main` — `gh pr merge` has no --base flag, so the base has to be
# rejected here instead of being chosen at merge time.
BOT_PR_JQ="[.[] | select(.headRefName | startswith(\"$BRANCH_PREFIX\"))
             | select(.isCrossRepository == false)
             | select(.author.login == \"$BOT_LOGIN\")
             | select(.baseRefName == \"main\")]"

# --- helpers ----------------------------------------------------------------

summary() { printf '%s\n' "$1"; printf '%s\n' "$1" >> "$GITHUB_STEP_SUMMARY"; }
die() { summary "$1"; exit 1; }

current_version() { grep -oP 'version = "\K[^"]+' "$NIX_FILE"; }
# Same, but read from a freshly fetched origin/main rather than the worktree.
main_version() { git show "origin/main:$NIX_FILE" | grep -oP 'version = "\K[^"]+'; }
fetch_main() { git fetch --quiet origin main; }
version_gt() { [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n1)" = "$1" ]; }
is_version() { [[ "$1" =~ ^[0-9]+(\.[0-9]+)*$ ]]; }

epoch() { date -u -d "$1" +%s; }
fmt_epoch() { date -u -d "@$1" '+%Y-%m-%d %H:%M UTC'; }
# Latest of the given epochs, plus one quarantine window.
eligible_epoch() {
  local ts
  ts=$(printf '%s\n' "$@" | sort -n | tail -n1)
  echo $((ts + QUARANTINE_DAYS * DAY))
}
eligible_at() { fmt_epoch "$(eligible_epoch "$@")"; }

deb_name() { printf 'helium-bin_%s-1_amd64.deb\n' "$1"; }
deb_url() { printf 'https://github.com/%s/releases/download/%s/%s\n' "$UPSTREAM" "$1" "$(deb_name "$1")"; }
prefetch_hash() { timeout 180 nix store prefetch-file --json "$(deb_url "$1")" | jq -r .hash; }

# Masks the two managed values so the rest of the file can be compared.
normalize_nix() {
  sed -E \
    -e 's|^([[:space:]]*version[[:space:]]*=[[:space:]]*")[^"]*(".*)$|\1@\2|' \
    -e 's|^([[:space:]]*sha256[[:space:]]*=[[:space:]]*")[^"]*(".*)$|\1@\2|'
}

bot_identity() {
  git config user.name "github-actions[bot]"
  git config user.email "41898282+github-actions[bot]@users.noreply.github.com"
}

# Only the version and hash lines of helium.nix are ever written.
set_nix_pin() {
  sed -i "s/version = \"[^\"]*\"/version = \"$1\"/" "$NIX_FILE"
  sed -i "s|sha256 = \"[^\"]*\"|sha256 = \"$2\"|" "$NIX_FILE"
}

# A branch without a PR is a leftover from an earlier failed run (closed PRs are
# rejected before we get here), so overwrite it.
push_branch() {
  if git ls-remote --exit-code --heads origin "$1" > /dev/null 2>&1; then
    git push --force origin "$1"
  else
    git push -u origin "$1"
  fi
}

fetch_releases() { gh api "repos/$UPSTREAM/releases?per_page=30" > "$RELEASES_JSON"; }

# "<published_at>\t<asset_updated_at>\t<asset_size>" for the exact .deb that
# helium.nix pins, empty when the release or that asset is unavailable. Matching
# the exact asset name (not a loose regex) keeps the timestamps used for the
# quarantine window tied to the artifact whose hash we pin.
release_meta() {
  jq -r --arg v "$1" --arg name "$(deb_name "$1")" '
    [.[] | select(.draft == false and .prerelease == false)]
    | map(select(.tag_name != null and .published_at != null)
          | select((.tag_name | sub("^v"; "")) == $v)) | first
    | if . == null then empty
      else [.assets[] | select(.name == $name)] as $a
      | if ($a | length) == 0 then empty
        else "\(.published_at)\t\($a | map(.updated_at) | max)\t\($a | map(.size) | max)"
        end
      end' "$RELEASES_JSON"
}

newest_release_version() {
  jq -r '[.[] | select(.draft == false and .prerelease == false)]
    | map(select(.tag_name != null and .published_at != null))
    | sort_by(.published_at) | last | .tag_name // empty' "$RELEASES_JSON" | sed 's/^v//'
}

# Quarantine PRs owned by this workflow (see BOT_PR_JQ).
# $1 = PR state, $2 = optional search query.
bot_prs() {
  local -a extra=()
  [ -n "${2:-}" ] && extra=(--search "$2")
  gh pr list --state "$1" --limit 100 "${extra[@]}" \
    --json "$BOT_PR_FIELDS" --jq "$BOT_PR_JQ"
}

# Value of a `key: value` line in the metadata block of a PR body.
pr_meta() { sed -n "s/^$2: //p" <<<"$1"; }

# Manual block: a bot PR for this branch that was closed without being merged.
# Checked both by head branch (survives branch deletion) and by title.
is_blocked() {
  local version=$1 by_branch by_title owner=${GITHUB_REPOSITORY%%/*}
  by_branch=$(gh api \
    "repos/$GITHUB_REPOSITORY/pulls?state=all&per_page=100&head=$owner:${BRANCH_PREFIX}$version" \
    --jq "[.[] | select(.merged_at == null) | select(.user.login == \"$BOT_LOGIN\")] | length")
  by_title=$(bot_prs all "in:title \"Helium to $version\"" \
    | jq --arg t "chore: update Helium to $version" \
      '[.[] | select(.title == $t and .mergedAt == null)] | length')
  [ "$by_branch" -gt 0 ] || [ "$by_title" -gt 0 ]
}

# --- quarantine PR content --------------------------------------------------

write_pr_body() {
  local version=$1 published=$2 asset_at=$3 asset_size=$4 hash=$5 eligible=$6
  cat > "$PR_BODY_FILE" <<EOF
Automated update to Helium \`$version\`.

| | |
|---|---|
| Upstream release | https://github.com/$UPSTREAM/releases/tag/$version |
| Published | $published |
| Asset last updated | $asset_at |
| Pin | \`$hash\` |
| Quarantine | $QUARANTINE_DAYS days |
| Eligible for merge | **$eligible** |

This PR is merged automatically once the quarantine window has elapsed. Until then it
is re-validated on every run: if upstream re-uploads the release asset, the hash is
re-pinned and the window restarts.

Closing this PR **without merging** permanently blocks \`$version\`; only a later
upstream release will get a new PR.

<!-- helium-update
version: $version
published_at: $published
asset_updated_at: $asset_at
asset_size: $asset_size
sha256: $hash
-->
EOF
}

open_quarantine_pr() {
  local version=$1 published=$2 asset_at=$3 asset_size=$4 branch hash eligible create_out

  is_version "$version" || die "Unexpected version string '$version'; refusing to open a quarantine PR."
  branch=$BRANCH_PREFIX$version

  bot_identity
  git checkout -B "$branch" origin/main

  hash=$(prefetch_hash "$version")
  set_nix_pin "$version" "$hash"
  nix build .#helium

  git add "$NIX_FILE"
  git commit -m "chore: update Helium to $version"
  push_branch "$branch"

  eligible=$(eligible_at "$(epoch "$published")" "$(epoch "$asset_at")" "$(date -u +%s)")
  write_pr_body "$version" "$published" "$asset_at" "$asset_size" "$hash" "$eligible"

  if ! create_out=$(gh pr create \
        --base main \
        --head "$branch" \
        --title "chore: update Helium to $version" \
        --body-file "$PR_BODY_FILE" 2>&1); then
    summary "Could not open the quarantine PR: $create_out"
    summary "Checks: (1) Settings > Actions > General > Workflow permissions must allow \"GitHub Actions to create and approve pull requests\"; (2) if a repository ruleset restricts who may open PRs or create \`$BRANCH_PREFIX*\` branches, add the GitHub Actions app to its bypass list."
    printf '%s\n' "$create_out" >&2
    exit 1
  fi
  summary "Opened quarantine PR: $create_out"
}

# Upstream replaced the asset behind an open PR: re-pin the hash and restart the
# window (the eligibility date is recomputed from the new asset timestamp).
repin_quarantine_pr() {
  local number=$1 branch=$2 version=$3 published=$4 asset_at=$5 asset_size=$6 hash eligible body old_asset_at

  is_version "$version" || die "Unexpected version string '$version'; refusing to re-pin $branch."

  bot_identity
  git fetch origin "$branch"
  git checkout -B "$branch" "origin/$branch"

  hash=$(prefetch_hash "$version")
  set_nix_pin "$version" "$hash"
  nix build .#helium

  git add "$NIX_FILE"
  if ! git diff --cached --quiet; then
    git commit -m "chore: re-pin Helium $version after upstream asset re-upload"
    git push origin "$branch"
  fi

  eligible=$(eligible_at "$(epoch "$published")" "$(epoch "$asset_at")" "$(date -u +%s)")
  body=$(gh pr view "$number" --json body --jq .body)
  old_asset_at=$(pr_meta "$body" asset_updated_at)
  body=$(sed -e "s/^asset_updated_at: .*/asset_updated_at: $asset_at/" \
             -e "s/^asset_size: .*/asset_size: $asset_size/" \
             -e "s/^sha256: .*/sha256: $hash/" \
             -e "s/| Eligible for merge | .* |/| Eligible for merge | **$eligible** |/" <<<"$body")
  # The pin is already pushed at this point: a failure to update the body or add
  # the comment must not abort the run (the window is recomputed from the API
  # timestamps on every release run anyway).
  printf '%s\n' "$body" > "$PR_BODY_FILE"
  if ! edit_out=$(gh pr edit "$number" --body-file "$PR_BODY_FILE" 2>&1); then
    summary "Re-pinned $version, but could not update the PR body: $edit_out"
  fi
  if ! comment_out=$(gh pr comment "$number" --body "Upstream re-uploaded the \`$version\` release asset (now: $asset_at). The pinned hash was updated to \`$hash\` and the quarantine window restarted; this PR is eligible from **$eligible**." 2>&1); then
    summary "Re-pinned $version, but could not comment on the PR: $comment_out"
  fi
  summary "Upstream re-uploaded the $version asset (asset_updated_at: ${old_asset_at:-unknown} -> $asset_at). Re-pinned the hash; the quarantine window restarts."
}

# --- merge gate -------------------------------------------------------------

# Verifies the exact commit that will be merged. Returns non-zero (with a
# summary explaining why) if anything is off; never merges unverified content.
verify_pr() {
  local number=$1 branch=$2 head_oid=$3 version=$4
  local changed tip base base_nix head_nix pinned_version pinned_hash upstream_hash

  # Every command substitution below is checked explicitly: the caller uses
  # `verify_pr ... || continue`, which disables `set -e` for this whole call
  # tree, so nothing here may rely on the shell aborting on failure.

  # 1. A plain dotted version, so nothing odd can reach the asset URL.
  is_version "$version" ||
    { summary "PR #$number has an unexpected version ($version) in its branch name; not merging."; return 1; }

  # 2. Exactly one file may change.
  changed=$(gh pr diff "$number" --name-only) ||
    { summary "PR #$number: could not read its diff; not merging."; return 1; }
  [ "$changed" = "$NIX_FILE" ] ||
    { summary "PR #$number changes unexpected files ($(tr '\n' ' ' <<<"$changed")); not merging."; return 1; }

  # 3. Verify the committed head, not "whatever the branch points at now", and
  #    refresh main so the base below is current.
  git fetch --quiet origin main "$branch" ||
    { summary "PR #$number: could not fetch main/$branch; not merging."; return 1; }
  tip=$(git rev-parse "origin/$branch") ||
    { summary "PR #$number: branch $branch is gone; not merging."; return 1; }
  [ "$tip" = "$head_oid" ] ||
    { summary "PR #$number moved during verification ($head_oid -> $tip); not merging."; return 1; }

  # 4. Everything outside the two managed values must be byte-identical to the
  #    merge base. The values are masked, so anything else that differs — an
  #    extra line, a changed comment, or an injected `; evil = ...` appended to
  #    the same line — shows up as a difference and is rejected. Merged
  #    helium.nix is evaluated (and its code run) by users, hence a hard gate.
  base=$(git merge-base origin/main "$head_oid") ||
    { summary "PR #$number shares no history with main; not merging."; return 1; }

  base_nix=$(git show "$base:$NIX_FILE") ||
    { summary "PR #$number: cannot read $NIX_FILE at the merge base; not merging."; return 1; }
  head_nix=$(git show "$head_oid:$NIX_FILE") ||
    { summary "PR #$number: cannot read $NIX_FILE at its head; not merging."; return 1; }

  [ "$base_nix" != "$head_nix" ] ||
    { summary "PR #$number does not change $NIX_FILE; not merging."; return 1; }

  if [ "$(normalize_nix <<<"$base_nix")" != "$(normalize_nix <<<"$head_nix")" ]; then
    summary "PR #$number modifies more than the version/sha256 values in $NIX_FILE; not merging."
    return 1
  fi

  pinned_version=$(git show "$head_oid:$NIX_FILE" | grep -oP 'version = "\K[^"]+') ||
    { summary "PR #$number: no version in $NIX_FILE at $head_oid; not merging."; return 1; }
  pinned_hash=$(git show "$head_oid:$NIX_FILE" | grep -oP 'sha256 = "\K[^"]+') ||
    { summary "PR #$number: no sha256 in $NIX_FILE at $head_oid; not merging."; return 1; }

  # 5. The pinned version must be the one the branch claims.
  [ "$pinned_version" = "$version" ] ||
    { summary "PR #$number pins $pinned_version but its branch claims $version; not merging."; return 1; }

  # 6. The hash must be what upstream serves right now.
  upstream_hash=$(prefetch_hash "$version") ||
    { summary "PR #$number: could not prefetch the upstream artifact; not merging."; return 1; }
  [ "$pinned_hash" = "$upstream_hash" ] ||
    { summary "PR #$number pins $pinned_hash but upstream now serves $upstream_hash; not merging (the propose job will re-pin and restart the window)."; return 1; }
}

# --- actions ----------------------------------------------------------------

action_propose() {
  local current candidate open_prs number branch version meta published asset_at asset_size
  local body body_asset_at body_asset_size

  current=$(current_version)
  fetch_releases

  if [ -n "$PROPOSE_VERSION" ]; then
    candidate=$PROPOSE_VERSION
  else
    candidate=$(newest_release_version)
  fi
  [ -n "$candidate" ] || { summary "No stable upstream release found."; return 0; }

  [ "$current" != "$candidate" ] ||
    { summary "$NIX_FILE already pins $candidate; nothing to propose."; return 0; }

  version_gt "$candidate" "$current" ||
    { summary "$NIX_FILE already pins $current, which is newer than $candidate; refusing to downgrade."; return 0; }

  # One quarantine PR at a time: newer releases queue up behind the open one so
  # that PRs never conflict with each other.
  open_prs=$(bot_prs open)
  if [ "$(jq 'length' <<<"$open_prs")" -gt 0 ]; then
    number=$(jq -r 'sort_by(.createdAt) | first | .number' <<<"$open_prs")
    branch=$(jq -r 'sort_by(.createdAt) | first | .headRefName' <<<"$open_prs")
    version=${branch#"$BRANCH_PREFIX"}

    meta=$(release_meta "$version")
    if [ -z "$meta" ]; then
      gh pr close "$number" --comment "The release \`$version\` is no longer available upstream (withdrawn or re-tagged). Closing this quarantine PR."
      summary "Closed PR #$number: release $version disappeared upstream."
      return 0
    fi
    read -r published asset_at asset_size <<<"$meta"

    body=$(gh pr view "$number" --json body --jq .body)
    body_asset_at=$(pr_meta "$body" asset_updated_at)
    body_asset_size=$(pr_meta "$body" asset_size)

    if [ "$body_asset_at" != "$asset_at" ] || [ "$body_asset_size" != "$asset_size" ]; then
      repin_quarantine_pr "$number" "$branch" "$version" "$published" "$asset_at" "$asset_size"
      return 0
    fi

    summary "Quarantine PR #$number for $version is pending (quarantined until $(eligible_at "$(epoch "$published")" "$(epoch "$asset_at")")). Not proposing $candidate yet."
    return 0
  fi

  meta=$(release_meta "$candidate")
  [ -n "$meta" ] || { summary "No amd64 .deb asset published for $candidate yet; will retry."; return 0; }
  read -r published asset_at asset_size <<<"$meta"

  if is_blocked "$candidate"; then
    summary "Version $candidate was manually rejected (its quarantine PR was closed without merging); not re-proposing it."
    return 0
  fi

  open_quarantine_pr "$candidate" "$published" "$asset_at" "$asset_size"
}

action_release() {
  local current prs number branch created head_oid version meta published asset_at eligible_ts
  local eligible_human reason merge_out del_out

  fetch_releases
  fetch_main
  current=$(main_version)

  prs=$(bot_prs open)
  if [ "$(jq 'length' <<<"$prs")" -eq 0 ]; then
    summary "No quarantine PRs are open."
    return 0
  fi

  bot_identity

  while IFS=$'\t' read -r number branch created head_oid; do
    version=${branch#"$BRANCH_PREFIX"}

    meta=$(release_meta "$version")
    if [ -z "$meta" ]; then
      gh pr close "$number" --comment "The release \`$version\` is no longer available upstream (withdrawn or re-tagged). Closing this quarantine PR."
      summary "Closed PR #$number: release $version disappeared upstream."
      continue
    fi
    read -r published asset_at _ <<<"$meta"

    # Never merge a version that main already has, or an older one.
    if ! version_gt "$version" "$current"; then
      gh pr close "$number" --comment "Main already pins \`$current\`. Closing this quarantine PR as obsolete."
      summary "Closed PR #$number: $version is not newer than main ($current)."
      continue
    fi

    eligible_ts=$(eligible_epoch "$(epoch "$published")" "$(epoch "$asset_at")" "$(epoch "$created")")
    eligible_human=$(fmt_epoch "$eligible_ts")

    if [ "$SKIP_QUARANTINE" = "true" ]; then
      reason="quarantine skipped via workflow_dispatch"
    elif [ "$(date -u +%s)" -ge "$eligible_ts" ]; then
      reason="quarantine window elapsed (eligible since $eligible_human)"
    else
      summary "PR #$number ($version) is quarantined until $eligible_human."
      continue
    fi

    verify_pr "$number" "$branch" "$head_oid" "$version" || continue

    # Re-read main after the verification fetch: a newer version merged while
    # this PR was quarantined must never be downgraded by the squash merge.
    current=$(main_version)
    if ! version_gt "$version" "$current"; then
      summary "main moved to $current while PR #$number was pending; not merging $version."
      continue
    fi

    # The PR title is reused as the squash commit subject, keeping the history
    # style intact; --match-head-commit pins the merge to the reviewed commit.
    # --delete-branch is not used: a failed cleanup would mask a real merge.
    if ! merge_out=$(gh pr merge "$number" --squash \
          --subject "chore: update Helium to $version" \
          --match-head-commit "$head_oid" 2>&1); then
      summary "Could not merge PR #$number: $merge_out"
      summary "Checks: a ruleset/branch protection on \`main\` (required reviews, required status checks, restricted push access) must let the GitHub Actions app merge, otherwise add it to the ruleset's bypass list."
      printf '%s\n' "$merge_out" >&2
      exit 1
    fi
    summary "Merged PR #$number: Helium $version ($reason)."

    if ! del_out=$(gh api -X DELETE "repos/$GITHUB_REPOSITORY/git/refs/heads/$branch" 2>&1); then
      summary "Merged, but could not delete branch $branch (harmless): $del_out"
    fi
    break
  done < <(jq -r 'sort_by(.createdAt) | .[] | [.number, .headRefName, .createdAt, .headRefOid] | @tsv' <<<"$prs")
}

case "${1:-}" in
  propose) action_propose ;;
  release) action_release ;;
  *)
    printf 'usage: %s {propose|release}\n' "$0" >&2
    exit 2
    ;;
esac
