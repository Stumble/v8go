#!/usr/bin/env bash
# Resolve freshly pushed v8go artifact modules with `go get`.
#
# The staging job pushes the artifact commit and resolves its new
# pseudo-versions immediately with GOPROXY=direct. Checksum verification against
# GOSUMDB stays on. The checksum database publishes a brand-new pseudo-version
# asynchronously and can answer "404 Not Found" for several minutes. It also
# answers 404 when its own fetch from GitHub fails. Go then prints the server's
# explanation under the lookup line, starting with a tab-indented "server
# response:" line. A failed attempt is retried, a bounded number of times, only
# when every diagnostic it printed is such a lookup miss, with or without that
# explanation. Any other diagnostic (a checksum mismatch, a VCS or permission
# error, ...) and a lookup that is still missing after the last attempt fail
# the step.
#
# The default budget waits 19 x 120 s = 38 min in total between attempts, plus
# the time each `go get` takes. The reference point is the Go module mirror FAQ
# (https://proxy.golang.org/): when a version was requested before it existed,
# a cached "not found" can take up to 30 minutes to expire. The checksum
# database answered with the mirror's error text, so a budget under 30 minutes
# might keep hitting one cached 404.
set -euo pipefail

attempts="${SUMDB_RETRY_ATTEMPTS:-20}"
delay="${SUMDB_RETRY_DELAY_SECONDS:-120}"
[[ "$attempts" =~ ^[1-9][0-9]*$ ]] || { echo "invalid SUMDB_RETRY_ATTEMPTS: $attempts" >&2; exit 2; }
[[ "$delay" =~ ^[0-9]+$ ]] || { echo "invalid SUMDB_RETRY_DELAY_SECONDS: $delay" >&2; exit 2; }
(( $# > 0 )) || { echo "usage: $0 module@version..." >&2; exit 2; }

progress_re='^go: downloading [^ ]+ [^ ]+$'
lookup_miss_re='^go: [^ ]+: [^ ]+: verifying module: [^ ]+: reading https://[^ ]+/lookup/[^ ]+: 404 Not Found$'
# cmd/go (web.HTTPError) prints the body of a 404 response on the next line,
# either as "\tserver response: <text>" or as "\tserver response:" followed by
# the text on tab-indented lines.
response_line_re=$'^\tserver response: .+$'
response_head_re=$'^\tserver response:$'

# Succeeds only if the log has at least one checksum-database lookup miss and
# nothing except lookup misses, their server responses and download progress.
only_lookup_misses() {
  local line saw_miss=false after_miss=false in_response=false
  while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ "$after_miss" == true && "$line" =~ $response_line_re ]]; then
      after_miss=false
      continue
    fi
    if [[ "$after_miss" == true && "$line" =~ $response_head_re ]]; then
      after_miss=false
      in_response=true
      continue
    fi
    if [[ "$in_response" == true && "$line" == $'\t'* ]]; then
      continue
    fi
    after_miss=false
    in_response=false
    [[ -z "$line" || "$line" =~ $progress_re ]] && continue
    [[ "$line" =~ $lookup_miss_re ]] || return 1
    saw_miss=true
    after_miss=true
  done <"$1"
  [[ "$saw_miss" == true ]]
}

log="$(mktemp)"
trap 'rm -f -- "$log"' EXIT

for (( attempt = 1; ; attempt++ )); do
  if GOPROXY=direct go get "$@" 2>"$log"; then
    cat "$log" >&2
    exit 0
  fi
  cat "$log" >&2
  if ! only_lookup_misses "$log"; then
    exit 1
  fi
  if (( attempt >= attempts )); then
    echo "checksum database lookup still answered 404 Not Found after $attempts attempts" >&2
    exit 1
  fi
  echo "checksum database lookup answered 404 Not Found (see the server response above, if any); retrying in ${delay}s (attempt $attempt/$attempts)" >&2
  sleep "$delay"
done
