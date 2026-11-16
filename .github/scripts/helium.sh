#!/usr/bin/env bash
#
# Helium quarantine automation, called by .github/workflows/update.yml.
#
#   helium.sh propose    open the quarantine PR for the next release, or refresh it
#   helium.sh release    squash-merge quarantine PRs whose window has elapsed
#
# Policy
#   `propose` opens `helium-update/<version>`, bumps helium.nix, pins the hash and
#   verifies the build. The PR is merged only after QUARANTINE_DAYS, counted from
#   the latest of upstream `published_at`, the asset's `updated_at` and the PR's
#   creation time — so a re-uploaded asset restarts the window. Closing a
#   quarantine PR without merging blocks that version for good.
#
# Trust
#   Only PRs this workflow opened count: same-repository head branch, targeting
#   `main`, authored by the token's bot account. That is the GitHub *account*, so
#   spoofing a name or email in the commit passes nothing. Identity is only the
#   cheap gate; `verify_pr` is the real one, because the merged helium.nix is
#   evaluated (and its code run) by users.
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

# The one place where "is this our PR" is decided.
BOT_PR_FIELDS='number,headRefName,baseRefName,createdAt,headRefOid,author,isCrossRepository,title,mergedAt'
BOT_PR_JQ="[.[] | select(.headRefName | startswith(\"$BRANCH_PREFIX\"))
             | select(.isCrossRepository == false)
             | select(.baseRefName == \"main\")
             | select(.author.login == \"$BOT_LOGIN\")]"

# --- helpers ----------------------------------------------------------------

summary() { printf '%s\n' "$1"; printf '%s\n' "$1" >> "$GITHUB_STEP_SUMMARY"; }
die() { summary "$1"; printf '%s\n' "$1" >&2; exit 1; }

current_version() { grep -oP 'version = "\K[^"]+' "$NIX_FILE"; }
main_version() { git show "origin/main:$NIX_FILE" | grep -oP 'version = "\K[^"]+'; }
is_version() { [[ "$1" =~ ^[0-9]+(\.[0-9]+)*$ ]]; }
version_gt() { [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n1)" = "$1" ]; }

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

# Only the version and hash values of helium.nix are ever written.
set_nix_pin() {
  sed -i "s/version = \"[^\"]*\"/version = \"$1\"/" "$NIX_FILE"
  sed -i "s|sha256 = \"[^\"]*\"|sha256 = \"$2\"|" "$NIX_FILE"
}

# Masks the two managed values, so the rest of the file can be compared byte-wise.
normalize_nix() {
  sed -E \
    -e 's|^([[:space:]]*version[[:space:]]*=[[:space:]]*")[^"]*(".*)$|\1@\2|' \
    -e 's|^([[:space:]]*sha256[[:space:]]*=[[:space:]]*")[^"]*(".*)$|\1@\2|'
}

bot_identity() {
  git config user.name "github-actions[bot]"
  git config user.email "41898282+github-actions[bot]@users.noreply.github.com"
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

# "<published_at>\t<asset_updated_at>" of the exact .deb helium.nix pins, empty
# when the release or that asset is not available.
release_meta() {
  jq -r --arg v "$1" --arg name "$(deb_name "$1")" '
    [.[] | select(.draft == false and .prerelease == false)]
    | map(select(.tag_name != null and .published_at != null)
          | select((.tag_name | sub("^v"; "")) == $v)) | first
    | if . == null then empty
      else [.assets[] | select(.name == $name)] as $a
      | if ($a | length) == 0 then empty
        else "\(.published_at)\t\($a | map(.updated_at) | max)"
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
  gh pr list --state "$1" --limit 100 "${extra[@]}" --json "$BOT_PR_FIELDS" --jq "$BOT_PR_JQ"
}

# Manual block: our PR for this branch was closed without being merged. Closed
# PRs keep their branch (we only delete merged ones), so this exact query is
# reliable and needs no search index.
is_blocked() {
  local owner=${GITHUB_REPOSITORY%%/*}
  [ "$(gh api \
    "repos/$GITHUB_REPOSITORY/pulls?state=all&per_page=100&head=$owner:${BRANCH_PREFIX}$1" \
    --jq "[.[] | select(.merged_at == null) | select(.user.login == \"$BOT_LOGIN\")] | length")" -gt 0 ]
}

# --- quarantine PR ----------------------------------------------------------

write_pr_body() {
  cat > "$PR_BODY_FILE" <<EOF
Automated update to Helium \`$1\`.

| | |
|---|---|
| Upstream release | https://github.com/$UPSTREAM/releases/tag/$1 |
| Pinned hash | \`$2\` |
| Quarantine | $QUARANTINE_DAYS days |

Merged automatically once the quarantine window has elapsed. If upstream re-uploads
the asset, this PR is re-pinned and the window restarts.

Closing this PR **without merging** blocks \`$1\` for good; only a later upstream
release gets a new PR.
EOF
}

open_quarantine_pr() {
  local version=$1 branch=$BRANCH_PREFIX$1 hash create_out

  is_version "$version" || die "Unexpected version '$version'; refusing to open a quarantine PR."

  bot_identity
  git checkout -B "$branch" origin/main

  hash=$(prefetch_hash "$version")
  set_nix_pin "$version" "$hash"
  nix build .#helium

  git add "$NIX_FILE"
  git commit -m "chore: update Helium to $version"
  push_branch "$branch"

  write_pr_body "$version" "$hash"
  if ! create_out=$(gh pr create --base main --head "$branch" \
        --title "chore: update Helium to $version" \
        --body-file "$PR_BODY_FILE" 2>&1); then
    summary "Could not open the quarantine PR: $create_out"
    summary "Checks: (1) Settings > Actions > General > Workflow permissions must allow \"GitHub Actions to create and approve pull requests\"; (2) if a ruleset restricts who may open PRs or create \`$BRANCH_PREFIX*\` branches, add the GitHub Actions app to its bypass list."
    exit 1
  fi
  summary "Opened quarantine PR: $create_out"
}

# Keeps an open PR's pin in sync with upstream. A changed hash means the asset
# was re-uploaded; the window restarts on its own, because eligibility is
# recomputed from the live asset timestamp on every release run.
repin_if_needed() {
  local number=$1 branch=$2 version=$3 pinned hash comment_out

  is_version "$version" || die "Unexpected version '$version' in branch $branch."
  pinned=$(git show "origin/$branch:$NIX_FILE" | grep -oP 'sha256 = "\K[^"]+')
  hash=$(prefetch_hash "$version")
  [ "$pinned" != "$hash" ] || return 0

  bot_identity
  git checkout -B "$branch" "origin/$branch"
  set_nix_pin "$version" "$hash"
  nix build .#helium
  git add "$NIX_FILE"
  git commit -m "chore: re-pin Helium $version after upstream asset re-upload"
  git push origin "$branch"

  # The pin is already pushed, so a failed comment must not abort the run.
  if ! comment_out=$(gh pr comment "$number" --body "Upstream re-uploaded the \`$version\` asset; the pin was updated to \`$hash\` and the quarantine window restarted." 2>&1); then
    summary "Re-pinned $version, but could not comment on PR #$number: $comment_out"
  fi
  summary "Upstream re-uploaded the $version asset; re-pinned to $hash and restarted the window."
}

# --- merge gate -------------------------------------------------------------

# Five checks, all failing closed with a one-line reason. The caller uses
# `verify_pr ... || continue`, which disables `set -e` in this call tree, so
# every command's status is checked explicitly.
verify_pr() {
  local number=$1 branch=$2 head_oid=$3 version=$4
  local base base_nix head_nix pinned_version pinned_hash upstream_hash

  # 1. The branch must point at the commit we are about to verify (and merge).
  git fetch --quiet origin main "$branch" ||
    { summary "PR #$number: could not fetch main/$branch; not merging."; return 1; }
  [ "$(git rev-parse "origin/$branch")" = "$head_oid" ] ||
    { summary "PR #$number no longer points at $head_oid; not merging."; return 1; }

  # 2. Only helium.nix may change.
  base=$(git merge-base origin/main "$head_oid") ||
    { summary "PR #$number shares no history with main; not merging."; return 1; }
  [ "$(git diff --name-only "$base" "$head_oid")" = "$NIX_FILE" ] ||
    { summary "PR #$number changes files other than $NIX_FILE; not merging."; return 1; }

  # 3. Inside helium.nix, everything except the version and sha256 values must be
  #    byte-identical to the merge base. Masking the values makes an injected
  #    `; evil = …` on the same line, an extra line or a changed comment show up
  #    as a difference. Merged helium.nix is evaluated by users: hard gate.
  base_nix=$(git show "$base:$NIX_FILE") ||
    { summary "PR #$number: cannot read $NIX_FILE at the merge base; not merging."; return 1; }
  head_nix=$(git show "$head_oid:$NIX_FILE") ||
    { summary "PR #$number: cannot read $NIX_FILE at $head_oid; not merging."; return 1; }
  if [ "$base_nix" = "$head_nix" ] ||
     [ "$(normalize_nix <<<"$base_nix")" != "$(normalize_nix <<<"$head_nix")" ]; then
    summary "PR #$number must change only the version/sha256 values of $NIX_FILE; not merging."
    return 1
  fi

  # 4. The pinned version must match the branch name, and be a plain dotted
  #    version because it is interpolated into the upstream URL.
  pinned_version=$(grep -oP 'version = "\K[^"]+' <<<"$head_nix") ||
    { summary "PR #$number: no version in $NIX_FILE; not merging."; return 1; }
  if ! is_version "$version" || [ "$pinned_version" != "$version" ]; then
    summary "PR #$number: branch version '$version' does not match pinned '$pinned_version'; not merging."
    return 1
  fi

  # 5. The pin must be what upstream serves right now.
  pinned_hash=$(grep -oP 'sha256 = "\K[^"]+' <<<"$head_nix") ||
    { summary "PR #$number: no sha256 in $NIX_FILE; not merging."; return 1; }
  upstream_hash=$(prefetch_hash "$version") ||
    { summary "PR #$number: could not prefetch the upstream artifact; not merging."; return 1; }
  [ "$pinned_hash" = "$upstream_hash" ] ||
    { summary "PR #$number pins $pinned_hash but upstream serves $upstream_hash; not merging (propose will re-pin and restart the window)."; return 1; }
}

# --- actions ----------------------------------------------------------------

action_propose() {
  local current candidate open_prs number branch version meta published asset_at

  current=$(current_version)
  fetch_releases

  candidate=${PROPOSE_VERSION:-$(newest_release_version)}
  [ -n "$candidate" ] || { summary "No stable upstream release found."; return 0; }
  [ "$current" != "$candidate" ] ||
    { summary "$NIX_FILE already pins $candidate; nothing to propose."; return 0; }
  version_gt "$candidate" "$current" ||
    { summary "$NIX_FILE already pins $current, which is newer than $candidate; refusing to downgrade."; return 0; }

  # One quarantine PR at a time: newer releases queue up behind the open one, so
  # PRs never conflict with each other.
  open_prs=$(bot_prs open)
  if [ "$(jq 'length' <<<"$open_prs")" -gt 0 ]; then
    number=$(jq -r 'sort_by(.createdAt) | first | .number' <<<"$open_prs")
    branch=$(jq -r 'sort_by(.createdAt) | first | .headRefName' <<<"$open_prs")
    version=${branch#"$BRANCH_PREFIX"}

    meta=$(release_meta "$version")
    if [ -z "$meta" ]; then
      gh pr close "$number" --comment "The release \`$version\` is no longer available upstream; closing this quarantine PR."
      summary "Closed PR #$number: release $version disappeared upstream."
      return 0
    fi
    read -r published asset_at <<<"$meta"

    git fetch --quiet origin "$branch"
    repin_if_needed "$number" "$branch" "$version"
    summary "Quarantine PR #$number for $version is pending (quarantined until $(eligible_at "$(epoch "$published")" "$(epoch "$asset_at")")). Not proposing $candidate yet."
    return 0
  fi

  meta=$(release_meta "$candidate")
  [ -n "$meta" ] || { summary "No amd64 .deb published for $candidate yet; will retry."; return 0; }
  if is_blocked "$candidate"; then
    summary "Version $candidate was closed without merging; not re-proposing it."
    return 0
  fi

  open_quarantine_pr "$candidate"
}

action_release() {
  local prs number branch created head_oid version meta published asset_at eligible_ts
  local eligible_human reason current merge_out del_out

  fetch_releases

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
      gh pr close "$number" --comment "The release \`$version\` is no longer available upstream; closing this quarantine PR."
      summary "Closed PR #$number: release $version disappeared upstream."
      continue
    fi
    read -r published asset_at <<<"$meta"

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

    # verify_pr just fetched main: never downgrade a newer release merged meanwhile.
    current=$(main_version)
    if ! version_gt "$version" "$current"; then
      gh pr close "$number" --comment "Main already pins \`$current\`; closing this quarantine PR."
      summary "Closed PR #$number: $version is not newer than main ($current)."
      continue
    fi

    # --match-head-commit pins the merge to the commit that was just verified.
    if ! merge_out=$(gh pr merge "$number" --squash \
          --subject "chore: update Helium to $version" \
          --match-head-commit "$head_oid" 2>&1); then
      summary "Could not merge PR #$number: $merge_out"
      summary "Checks: a ruleset/branch protection on \`main\` (required reviews, required status checks, restricted push access) must let the GitHub Actions app merge, otherwise add it to the ruleset's bypass list."
      exit 1
    fi
    summary "Merged PR #$number: Helium $version ($reason)."

    # Cleanup is separate so a failure cannot mask a successful merge.
    if ! del_out=$(gh api -X DELETE "repos/$GITHUB_REPOSITORY/git/refs/heads/$branch" 2>&1); then
      summary "Merged, but could not delete branch $branch (harmless): $del_out"
    fi
    break
  done < <(jq -r 'sort_by(.createdAt) | .[] | [.number, .headRefName, .createdAt, .headRefOid] | @tsv' <<<"$prs")
}

case "${1:-}" in
  propose) action_propose ;;
  release) action_release ;;
  *) printf 'usage: %s {propose|release}\n' "$0" >&2; exit 2 ;;
esac
