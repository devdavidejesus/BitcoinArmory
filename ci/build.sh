#!/usr/bin/env bash
# Runs a build command, keeps its output in a file and, if it fails, puts the
# errors in the job summary.
#
#   ci/build.sh <log file> <command> [<argument>...]
set -uo pipefail

log="$1"
shift
mkdir -p "$(dirname "${log}")"
"$@" 2>&1 | tee "${log}"
rc=${PIPESTATUS[0]}
[[ ${rc} -ne 0 ]] || exit 0

export LC_ALL=C
errors="$(tr -d '\r' < "${log}" |
  grep -aE -A 4 'error:|undefined reference|multiple definition|^FAILED:|cannot find -l|\*\*\* ' |
  cut -c1-300 | head -n 150)"
echo
echo "Build errors:"
printf '%s\n' "${errors}"
if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
  { echo "- :x: **build** (exit code ${rc})"; echo; echo '~~~'
    printf '%s\n' "${errors}"; echo '~~~'; echo; } >> "${GITHUB_STEP_SUMMARY}"
fi
exit "${rc}"
