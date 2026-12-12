#!/usr/bin/env bash
# Moves the pallas pin of the Dolos branch one step toward the green head of the pallas branch.
# Usage: PALLAS=<owner/repo@branch> DOLOS=<owner/repo@branch> CANDIDATE_REPO=<owner/repo> WORKFLOW=<workflow file> bash pin.sh
# A step pushes a pin commit built on the Dolos head to a candidate branch of CANDIDATE_REPO named by both commits,
# or fast forwards the Dolos branch to that commit once its ci-passed succeeded and the Dolos head has not moved.
# PIN_MODE is propose, the default, which prints the fast forward in place of making it, or apply.
# PALLAS_SHA names a commit of the pallas branch to pin in place of its head, and EVENT the event that started the run.
# CANDIDATE_PUSH_TOKEN pushes to CANDIDATE_REPO, DOLOS_PUSH_TOKEN updates the Dolos branch, and gh reads with GH_TOKEN.
# A stop or a fast forward to propose fails every dispatched run and every run after one that printed another verdict.
# GIT_SERVER is the URL repositories are fetched from and pushed to, https://github.com when unset.
set -uo pipefail
export LC_ALL=C GIT_TERMINAL_PROMPT=0
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "$here/lib.sh"
pallas=${PALLAS:?PALLAS}; dolos=${DOLOS:?DOLOS}
pallas_repo=${pallas%@*}; pallas_branch=${pallas#*@}
dolos_repo=${dolos%@*}; dolos_branch=${dolos#*@}
candidate_repo=${CANDIDATE_REPO:?CANDIDATE_REPO}; workflow=${WORKFLOW:?WORKFLOW}
mode=${PIN_MODE:-propose}
server=${GIT_SERVER:-https://github.com}
bot='github-actions[bot]'
bot_email='41898282+github-actions[bot]@users.noreply.github.com'

verdict() { echo "VERDICT pin: $*"; }
unresolved() { verdict "UNRESOLVED $*"; exit 1; }
refused() { verdict "REFUSED $*"; exit 1; }
indent() { sed 's/^/  /'; }
# Prints the verdict of a stop or proposal, and fails unless the run is not dispatched and the latest completed run of
# the workflow printed the same verdict.
report() {
  local line="VERDICT pin: $*" run last
  echo "$line"
  [ "${EVENT:-}" = workflow_dispatch ] && exit 1
  run=$(read_api "repos/$candidate_repo/actions/workflows/$workflow/runs?status=completed&per_page=1" '.workflow_runs[0].id // "none"')
  [ -n "$run" ] || { echo "UNRESOLVED the runs of $workflow"; exit 1; }
  [ "$run" != none ] || exit 1
  last=$(run_verdict "$candidate_repo" "$run")
  [ -n "$last" ] || { echo "UNRESOLVED the log of run $run"; exit 1; }
  [ "$last" = "$line" ] || exit 1
  echo "SEEN by run $run, which printed the same verdict"
  exit 0
}

case $mode in propose | apply) ;; *) refused "PIN_MODE '$mode' is neither propose nor apply" ;; esac
echo "MODE $mode"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
repo="$work/dolos"
git init -q "$repo"
g() { git -C "$repo" "$@"; }
# Pushes refspec $3 to repository URL $2 with token $1 and prints git's report.
push() {
  local auth
  auth=$(printf 'x-access-token:%s' "$1" | base64 | tr -d '\n')
  GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=http.extraheader GIT_CONFIG_VALUE_0="AUTHORIZATION: basic $auth" \
    g push --porcelain "$2" "$3" 2>&1
}

if [ -n "${PALLAS_SHA:-}" ]; then
  [[ $PALLAS_SHA =~ ^[0-9a-f]{40}$ ]] || refused "PALLAS_SHA '$PALLAS_SHA' is not a full hash"
  p=$PALLAS_SHA
  g fetch -q --filter=tree:0 "$server/$pallas_repo.git" "+refs/heads/$pallas_branch:refs/pallas" 2>/dev/null \
    || unresolved "commits of $pallas"
  g merge-base --is-ancestor "$p" refs/pallas 2>/dev/null || refused "pallas $p is not held by $pallas"
else
  p=$(live_head "$pallas_repo" "$pallas_branch")
  [ -n "$p" ] || unresolved "head of $pallas"
fi
echo "PALLAS $p"
green=$(ci_passed "$pallas_repo" "$p")
[ -n "$green" ] || unresolved "ci-passed of pallas $p"
case $green in success\ *) ;; *) verdict "WAITING pallas $p has ci-passed $green"; exit 0 ;; esac

t=$(live_head "$dolos_repo" "$dolos_branch")
[ -n "$t" ] || unresolved "head of $dolos"
echo "DOLOS $t"
lock=$(gh api -H 'Accept: application/vnd.github.raw+json' "repos/$dolos_repo/contents/Cargo.lock?ref=$t" 2>/dev/null) \
  || unresolved "Cargo.lock of $dolos at $t"
pins=$(lock_pins <<<"$lock")
if [ "$pins" = "$p" ]; then verdict "CURRENT $dolos at $t pins pallas $p"; exit 0; fi
echo "PINS ${pins//$'\n'/ }"
name="candidate/pallas-$p/dolos-$t"
listed=$(git ls-remote "$server/$candidate_repo.git" "refs/heads/$name" 2>/dev/null) || unresolved "branch $name of $candidate_repo"
c=${listed%%[[:space:]]*}

if [ -z "$c" ]; then
  [ -n "${CANDIDATE_PUSH_TOKEN:-}" ] || unresolved "CANDIDATE_PUSH_TOKEN is empty"
  g fetch -q "$server/$dolos_repo.git" "+refs/heads/$dolos_branch:refs/dolos" 2>/dev/null || unresolved "commits of $dolos"
  fetched=$(g rev-parse refs/dolos)
  [ "$fetched" = "$t" ] || { verdict "MOVED $dolos moved from $t to $fetched, the next run pins on it"; exit 0; }
  g checkout -q --detach "$t" || unresolved "checkout of $dolos at $t"
  entry="git = \"https://github.com/${pallas_repo//./\\.}(\\.git)?\""
  entries=$(grep -cE "$entry" "$repo/Cargo.toml")
  sed -E "\\|$entry| s|rev = \"[0-9a-f]{40}\"|rev = \"$p\"|" "$repo/Cargo.toml" > "$work/Cargo.toml" && mv "$work/Cargo.toml" "$repo/Cargo.toml"
  moved=$(grep -E "$entry" "$repo/Cargo.toml" | grep -cF "rev = \"$p\"")
  [ "$entries" -gt 0 ] && [ "$moved" = "$entries" ] \
    || report "STOPPED $moved of the $entries $pallas_repo entries of Cargo.toml at $t moved to $p"
  echo "ENTRIES $entries"
  (cd "$repo" && cargo +stable update --workspace --quiet) > "$work/cargo.log" 2>&1 \
    || { indent < "$work/cargo.log"; unresolved "cargo update of the pin of pallas $p at $t"; }
  if ! diff <(g show "$t:Cargo.lock" | lock_without_pallas) <(lock_without_pallas < "$repo/Cargo.lock") > "$work/lock.diff"; then
    indent < "$work/lock.diff"
    report "STOPPED the pin of pallas $p moves Cargo.lock entries other than pallas at $t"
  fi
  after=$(lock_pins < "$repo/Cargo.lock")
  [ "$after" = "$p" ] || report "STOPPED Cargo.lock pins pallas at ${after//$'\n'/ } after the pin of $p at $t"
  g add Cargo.toml Cargo.lock
  GIT_AUTHOR_NAME=$bot GIT_AUTHOR_EMAIL=$bot_email GIT_COMMITTER_NAME=$bot GIT_COMMITTER_EMAIL=$bot_email \
    g commit -q -m "pin pallas $p of $pallas_branch" -m "- Cargo.toml, Cargo.lock: every pallas rev moves to ${p:0:8}" \
    || unresolved "commit of the pin of pallas $p at $t"
  c=$(g rev-parse HEAD)
  out=$(push "$CANDIDATE_PUSH_TOKEN" "$server/$candidate_repo.git" "$c:refs/heads/$name") \
    || { indent <<<"$out"; unresolved "push of $c to $candidate_repo@$name"; }
  verdict "CANDIDATE pushed $c to $candidate_repo@$name"
  exit 0
fi

echo "CANDIDATE $c"
parents=$(read_api "repos/$candidate_repo/commits/$c" '[.parents[].sha] | join(" ")')
[ -n "$parents" ] || unresolved "parents of candidate $c"
[ "$parents" = "$t" ] || refused "candidate $c on $candidate_repo@$name has parents $parents, not $t"
ci=$(ci_passed "$candidate_repo" "$c")
[ -n "$ci" ] || unresolved "ci-passed of candidate $c"
case $ci in
  success\ *) ;;
  failure\ *) report "STOPPED candidate $c of pallas $p on $dolos at $t failed ci-passed at ${ci#failure }" ;;
  *) verdict "PENDING candidate $c has ci-passed $ci"; exit 0 ;;
esac
can_push=false
if [ -n "${DOLOS_PUSH_TOKEN:-}" ]; then
  can_push=$(GH_TOKEN=$DOLOS_PUSH_TOKEN read_api "repos/$dolos_repo" .permissions.push)
  [ -n "$can_push" ] || can_push=unresolved
fi
now=$(live_head "$dolos_repo" "$dolos_branch")
[ -n "$now" ] || unresolved "head of $dolos"
[ "$now" = "$t" ] || { verdict "MOVED $dolos moved from $t to $now, the next run pins on it"; exit 0; }
[ "$mode" = apply ] || report "WOULD-SEND $c to $dolos, its token can push: $can_push"
[ "$can_push" = true ] || report "STOPPED the token for $dolos_repo cannot push: $can_push"
g fetch -q "$server/$candidate_repo.git" "+refs/heads/$name:refs/candidate" 2>/dev/null || unresolved "commits of $candidate_repo@$name"
[ "$(g rev-parse refs/candidate)" = "$c" ] || unresolved "$candidate_repo@$name moved from $c"
id=$(GH_TOKEN=$DOLOS_PUSH_TOKEN read_api "repos/$dolos_repo" .node_id)
[ -n "$id" ] || unresolved "node id of $dolos_repo"
# The update moves the branch only while it points at $t, and only to a descendant of it.
# shellcheck disable=SC2016
update='mutation($id: ID!, $name: GitRefname!, $before: GitObjectID!, $after: GitObjectID!) { updateRefs(input: {repositoryId: $id, refUpdates: [{name: $name, beforeOid: $before, afterOid: $after, force: false}]}) { clientMutationId } }'
if out=$(GH_TOKEN=$DOLOS_PUSH_TOKEN gh api graphql -f query="$update" -f id="$id" -f name="refs/heads/$dolos_branch" -f before="$t" -f after="$c" 2>&1); then
  verdict "SENT $c to $dolos"
  exit 0
fi
indent <<<"$out"
now=$(live_head "$dolos_repo" "$dolos_branch")
[ -n "$now" ] || unresolved "head of $dolos after the update to $c failed"
[ "$now" = "$t" ] || { verdict "MOVED $dolos refused the fast forward to $c, the next run pins on its head"; exit 0; }
unresolved "update of $dolos from $t to $c"
