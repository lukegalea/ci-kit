# shellcheck shell=bash
# Pure decision functions for tree-dedupe. No network, no git: the caller
# fetches the JSON and passes it in, so test/run.sh can drive them with fixtures.

# event_may_skip EVENT REF
# Prints why a run of this event may not skip, and returns 1; returns 0 when it
# may. Only a push to a branch and a pull request may skip. Tags, merge queues,
# schedules, manual dispatches and every other event always run in full.
event_may_skip() {
  local event="$1" ref="$2"
  case "$ref" in
    refs/tags/*)
      echo "a tag run never skips"
      return 1
      ;;
  esac
  case "$event" in
    push | pull_request) return 0 ;;
    *)
      echo "a ${event} run never skips"
      return 1
      ;;
  esac
}

# workflow_path WORKFLOW_REF REPOSITORY
# "owner/repo/.github/workflows/ci.yml@refs/heads/main" -> ".github/workflows/ci.yml"
workflow_path() {
  local ref="${1%%@*}"
  echo "${ref#"$2"/}"
}

# marker_name WORKFLOW_PATH TREE
# The artifact a run uploads when it tests a tree in full. Artifact names may
# not contain "/", so the workflow path is flattened.
marker_name() {
  local slug
  slug="$(printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '-')"
  echo "tree-dedupe-${slug}-$2"
}

# vouch RUN_JSON JOBS_JSON REQUIRED WORKFLOW_PATH REPOSITORY SELF_RUN_ID
# RUN_JSON is GET /repos/{repo}/actions/runs/{id}; JOBS_JSON is its
# /jobs?filter=latest. REQUIRED is a newline- or comma-separated list of job
# names. Prints "ok" when the run vouches for the tree, else the reason it does
# not.
#
# A required name N matches the jobs named N, "N (...)" (a matrix leg) and
# "N / ..." (a job of a called reusable workflow). At least one job must match
# and every match must have succeeded.
vouch() {
  jq -nr \
    --argjson run "$1" \
    --argjson jobs "$2" \
    --arg required "$3" \
    --arg wf "$4" \
    --arg repo "$5" \
    --arg self "$6" '
    def matches($n): .name == $n
      or (.name | startswith($n + " ("))
      or (.name | startswith($n + " / "));
    ($required | split("[,\n]"; null) | map(gsub("^\\s+|\\s+$"; "")) | map(select(. != ""))) as $req
    | if ($run.id | tostring) == $self then "it is this run"
      elif $run.status != "completed" then "it has not completed (\($run.status))"
      elif $run.conclusion != "success" then "it concluded \($run.conclusion)"
      elif ($run.path | sub("@.*$"; "")) != $wf then "it is a run of \($run.path), not \($wf)"
      elif ($run.head_repository.full_name // "") != $repo then
        "it ran on \($run.head_repository.full_name // "an unknown repository"), not \($repo)"
      else
        ([ $req[] as $n
           | ($jobs.jobs | map(select(matches($n)))) as $m
           | if ($m | length) == 0 then "its required job \"\($n)\" did not run"
             elif ($m | all(.conclusion == "success")) | not then
               "its required job \"\($n)\" did not succeed (\($m | map(.conclusion) | unique | join(", ")))"
             else empty end
         ] | first) // "ok"
      end'
}

# marker_ok MARKER_JSON TREE RUN_JSON
# MARKER_JSON is the marker.json inside the vouching run's marker artifact;
# RUN_JSON is the run (as for vouch). Prints "ok" when the marker says that this
# run tested TREE, else the reason it does not. The artifact's name names a tree
# too, but a name is only a label: the vouch rests on what the run wrote down.
#
# The marker must record TREE and this run's URL. A push run must also record
# the commit the runs API says it ran (a pull request's run tests GitHub's merge
# commit, which the API does not report, so there the tree is the only check).
marker_ok() {
  jq -nr \
    --arg marker "$1" \
    --arg tree "$2" \
    --argjson run "$3" '
    ($marker | try fromjson catch null) as $m
    | if ($m | type) != "object" then "its marker is not a JSON object"
      elif ($m.tree // "") != $tree then "its marker records tree \($m.tree // "none"), not \($tree)"
      elif (($m.run // "") | endswith("/actions/runs/\($run.id)")) | not then
        "its marker was written by \($m.run // "no run"), not run \($run.id)"
      elif ($m.event // "") != ($run.event // "") then
        "its marker records event \($m.event // "none"), but the run is a \($run.event // "unknown") run"
      elif $run.event == "push" and ($m.sha // "") != ($run.head_sha // "") then
        "its marker records commit \($m.sha // "none"), but the run tested \($run.head_sha // "an unknown commit")"
      else "ok" end'
}
