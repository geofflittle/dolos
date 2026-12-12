# shellcheck shell=bash
# Functions the pallas pin scripts share, read with "source".

# Prints the response to a GET of API path $1 filtered by jq filter $2, or nothing when the read fails.
read_api() {
  local out
  out=$(gh api "$1" -q "$2" 2>/dev/null) && printf '%s\n' "$out"
}

# Prints the commit at the head of branch $2 of repository $1, or nothing when the read fails.
live_head() { read_api "repos/$1/git/ref/heads/$2" .object.sha; }

# Prints the last verdict line the Pin step of run $2 of repository $1 printed, "none" when it printed none,
# or nothing when the read fails.
run_verdict() {
  local log
  log=$(gh run view "$2" -R "$1" --log 2>/dev/null) || return 0
  awk -F '\t' '$1 == "Pin" && $2 == "Pin" && sub(/^[^ ]+ VERDICT pin: /, "VERDICT pin: ", $3) { last = $3 }
    END { print (last == "" ? "none" : last) }' <<<"$log"
}

# Prints the state of the latest ci-passed check run of each suite at commit $2 in repository $1, or nothing when the read fails.
# The state is "none", "pending" while any is unfinished, "success" when all succeeded or "failure" otherwise,
# the last two followed by the latest time a deciding run completed.
ci_passed() {
  read_api "repos/$1/commits/$2/check-runs?check_name=ci-passed&per_page=100" \
    '[.check_runs[]] | if length == 0 then "none"
      elif any(.status != "completed") then "pending"
      elif all(.conclusion == "success") then "success " + (map(.completed_at) | max)
      else "failure " + (map(select(.conclusion != "success") | .completed_at) | max) end'
}

# Prints the Cargo.lock on stdin without its pallas packages, the packages named pallas or pallas-*.
lock_without_pallas() {
  awk 'BEGIN { RS = ""; ORS = "\n\n" } !/(^|\n)name = "pallas(-[^"]*)?"(\n|$)/ { print }'
}

# Prints each commit the pallas packages of the Cargo.lock on stdin are pinned to, once and sorted,
# with "unpinned" for a package whose source names no commit.
lock_pins() {
  awk 'BEGIN { RS = "" } /(^|\n)name = "pallas(-[^"]*)?"(\n|$)/ {
    if (match($0, /\nsource = "git[+][^"#]*#[0-9a-f]+"/)) { s = substr($0, RSTART, RLENGTH); sub(/.*#/, "", s); sub(/"$/, "", s); print s }
    else print "unpinned"
  }' | sort -u
}
