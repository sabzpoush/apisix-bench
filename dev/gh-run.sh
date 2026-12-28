#!/usr/bin/env bash
# Workstation helper (not used by the workflows): follow a GitHub Actions run of
# this repo with the git credential stored for github.com. There is no `gh` here.
#
#   dev/gh-run.sh wait <full-commit-sha> [max-seconds]   wait for the newest run of that commit, print its steps
#   dev/gh-run.sh log <job-id> [grep-pattern]            print a job's log (timestamps removed)
#   dev/gh-run.sh runs [branch]                          list the last runs
#
# `wait` needs the full 40-character SHA: git rev-parse HEAD
set -uo pipefail

REPO="${GH_REPO:-sabzpoush/apisix-bench}"
export GIT_TERMINAL_PROMPT=0 GCM_INTERACTIVE=never
TOKEN="$(printf 'protocol=https\nhost=github.com\n\n' | git credential fill 2>/dev/null | sed -n 's/^password=//p')"
[ -n "$TOKEN" ] || { echo "no github.com credential stored" >&2; exit 1; }
PY="$(command -v python3 || command -v python)"

api() {
  curl -sS -L -m 60 --retry 3 -H "Authorization: Bearer $TOKEN" -H "User-Agent: curl" \
    -H "Accept: application/vnd.github+json" "https://api.github.com/repos/$REPO/$1"
}

case "${1:-}" in
  wait)
    sha="${2:?full commit sha}"; max="${3:-2400}"
    end=$((SECONDS + max))
    while :; do
      line="$(api "actions/runs?head_sha=$sha&per_page=5" | "$PY" -c "
import json,sys
try: d=json.load(sys.stdin)
except Exception: print('ERR parse'); raise SystemExit
r=d.get('workflow_runs') or []
print(r[0]['id'], r[0]['status'], r[0]['conclusion'], r[0]['html_url']) if r else print('NONE', d.get('message',''))
")"
      set -- $line
      [ "${2:-}" = "completed" ] && break
      if [ "$SECONDS" -ge "$end" ]; then echo "timeout waiting: $line"; exit 2; fi
      sleep 20
    done
    echo "RUN: $line"
    api "actions/runs/$1/jobs" | "$PY" -c "
import json,sys
d=json.load(sys.stdin)
for j in d.get('jobs',[]):
    print('JOB', j['id'], j['name'], j['status'], j['conclusion'])
    for s in j['steps']:
        print('  %-40s %-10s %s -> %s' % (s['name'], s['conclusion'], (s.get('started_at') or '')[11:19], (s.get('completed_at') or '')[11:19]))
"
    [ "${3:-}" = "success" ]
    ;;
  log)
    job="${2:?job id}"
    if [ -n "${3:-}" ]; then
      api "actions/jobs/$job/logs" | sed -E 's/^[0-9T:.-]+Z //' | grep -E "$3"
    else
      api "actions/jobs/$job/logs" | sed -E 's/^[0-9T:.-]+Z //'
    fi
    ;;
  runs)
    q="actions/runs?per_page=15"; [ -z "${2:-}" ] || q="$q&branch=$2"
    api "$q" | "$PY" -c "
import json,sys
for r in json.load(sys.stdin).get('workflow_runs',[]):
    print(r['id'], r['head_branch'], r['head_sha'][:7], r['status'], r['conclusion'], r['created_at'])
"
    ;;
  *) sed -n '2,10p' "$0"; exit 1 ;;
esac
