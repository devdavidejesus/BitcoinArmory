#!/usr/bin/env bash
# Runs the gtest suites, one process per suite, and fails if any of them fails.
#
#   ci/run_tests.sh <folder with the test binaries> [<suite>...]
#
# Without suite names it runs every *Tests binary in the folder (*Tests.exe on
# Windows). Each suite runs from that folder, with a fresh HOME (and APPDATA on
# Windows) that has an empty Bitcoin Core blocks folder (the ScrAddrFilter
# tests look for one, see #913) and a time limit (TEST_TIME_LIMIT seconds,
# default 3600; KNOWN_TIME_LIMIT for each known failure run on its own,
# default 900).
#
# Tests that match a pattern in ci/known_failures.txt are left out of that
# run, then run on their own: they are reported, and don't fail the job unless
# AddressSanitizer reports an error in them. A pattern followed by @linux,
# @macos or @windows applies only there. When it runs every suite, it also
# notes the patterns that match no test.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
dir="$(cd "$1" && pwd)" || exit 2
shift
limit="${TEST_TIME_LIMIT:-3600}"
known_limit="${KNOWN_TIME_LIMIT:-900}"
logs="${TEST_LOG_DIR:-${dir}/ci-logs}"
mkdir -p "${logs}"

# ${1+"$@"}: bash 3.2 (macOS) takes an empty "$@" as unbound under set -u
suites=(${1+"$@"})
all_suites=0
if [[ ${#suites[@]} -eq 0 ]]; then
  all_suites=1
  for f in "${dir}"/*Tests "${dir}"/*Tests.exe; do
    [[ -f "${f}" && -x "${f}" ]] && suites+=("$(basename "${f}")")
  done
fi
if [[ ${#suites[@]} -eq 0 ]]; then
  echo "no test binaries in ${dir}"
  exit 1
fi

# macOS allows 256 open files per process, the DB_FULL tests need more (#832).
# Only the soft limit, and only upwards: the hard limit stays as it is
soft="$(ulimit -Sn)"
if [[ "${soft}" != unlimited && "${soft}" -lt 4096 ]]; then
  ulimit -Sn 4096 2>/dev/null || ulimit -Sn "$(ulimit -Hn)" 2>/dev/null || true
fi

case "$(uname -s)" in
  Darwin) platform=macos ;;
  Linux) platform=linux ;;
  MINGW* | MSYS* | CYGWIN*) platform=windows ;;
  *) platform=other ;;
esac

# known failures: a gtest pattern per line, then optional @<platform> words,
# then a note; # starts a comment. The || keeps a last line without a newline
known=()
while read -r pattern rest || [[ -n "${pattern:-}" ]]; do
  # a checkout with CRLF line ends leaves a \r at the end of the line
  pattern="${pattern%$'\r'}"
  rest="${rest%$'\r'}"
  [[ -z "${pattern}" || "${pattern}" == \#* ]] && continue
  read -r -a words <<< "${rest}"
  scoped=0
  here_too=0
  for word in ${words[@]+"${words[@]}"}; do
    [[ "${word}" == @* ]] || break
    scoped=1
    [[ "${word}" == "@${platform}" ]] && here_too=1
  done
  [[ ${scoped} -eq 0 || ${here_too} -eq 1 ]] && known+=("${pattern}")
done < "${here}/known_failures.txt"
exclude="$(IFS=:; echo "${known[*]+${known[*]}}")"

run_suite() { # <suite> <log> <time limit> <gtest filter>
  local suite="$1" log="$2" seconds="$3" filter="$4" home rc appdata=""
  home="$(mktemp -d)" || return 1
  mkdir -p "${home}/.bitcoin/blocks" "${home}/Library/Application Support/Bitcoin/blocks" \
    "${home}/Bitcoin/blocks"
  # on Windows (MSYS2) the default folders hang off APPDATA, in Windows form
  if command -v cygpath > /dev/null; then
    appdata="$(cygpath -w "${home}")" || { echo "cygpath failed" > "${log}"; rm -rf "${home}"; return 1; }
  fi
  (
    cd "${dir}" || exit 1
    [[ -z "${appdata}" ]] || export APPDATA="${appdata}"
    HOME="${home}" perl -e 'alarm shift @ARGV; exec @ARGV or exit 127' \
      "${seconds}" "./${suite}" "--gtest_filter=${filter}"
  ) > "${log}" 2>&1
  rc=$?
  rm -rf "${home}"
  return ${rc}
}

# each result is printed as soon as it is known (a job that runs out of time
# still shows how far it got), and again all together at the end
summary=()
report() { echo "$1"; summary+=("$1"); }
failed=0
matched=":"
for suite in "${suites[@]}"; do
  if [[ ! -x "${dir}/${suite}" ]]; then
    report "${suite}: not built"
    failed=1
    continue
  fi
  log="${logs}/${suite}.log"
  start=${SECONDS}
  run_suite "${suite}" "${log}" "${limit}" "*${exclude:+-${exclude}}"
  rc=$?
  passed="$(grep -m1 -oE '^\[  PASSED  \] [0-9]+' "${log}" | grep -oE '[0-9]+$')"
  # tr: the logs have CRLF line ends on Windows
  fails="$(tr -d '\r' < "${log}" | grep -E '^\[  FAILED  \] [A-Za-z_0-9]+\.[A-Za-z_0-9/]+$' | sed 's/^\[  FAILED  \] //' | sort -u | tr '\n' ' ')"
  if [[ ${rc} -ne 0 || -z "${passed}" || "${passed}" -eq 0 ]]; then
    failed=1
    if [[ ${rc} -eq 142 ]]; then
      fails+="(time limit of ${limit}s reached) "
    elif [[ ${rc} -gt 128 ]]; then
      fails+="(ended by signal $((rc - 128)), see the log) "
    elif [[ ${rc} -eq 0 ]]; then
      fails+="(no test ran) "
    elif [[ -z "${fails}" ]]; then
      fails+="(see the log) "
    fi
    report "${suite}: FAILED rc=${rc} ${fails}($((SECONDS - start))s)"
  else
    report "${suite}: ${passed} passed ($((SECONDS - start))s)"
  fi

  # the known failures that are in this suite, on their own
  for pattern in ${known[@]+"${known[@]}"}; do
    list="$(cd "${dir}" && HOME=/nonexistent perl -e 'alarm shift @ARGV; exec @ARGV or exit 127' \
      120 "./${suite}" --gtest_filter="${pattern}" --gtest_list_tests 2>/dev/null)"
    if [[ $? -eq 142 ]]; then
      failed=1
      report "  known failure ${pattern}: listing the tests timed out (counted)"
      matched+="${pattern}:"
      continue
    fi
    listed="$(printf '%s\n' "${list}" | grep -c '^  ')"
    [[ "${listed}" -gt 0 ]] || continue
    matched+="${pattern}:"
    klog="${logs}/${suite}-known-${pattern//[^A-Za-z0-9_]/_}.log"
    run_suite "${suite}" "${klog}" "${known_limit}" "${pattern}"
    rc=$?
    if grep -q 'ERROR: AddressSanitizer' "${klog}"; then
      # a memory error is never the known failure
      failed=1
      report "  known failure ${pattern}: AddressSanitizer error, see the log (counted)"
    elif [[ ${rc} -eq 0 ]] && grep -qE '^\[  PASSED  \] [1-9]' "${klog}"; then
      report "  known failure ${pattern}: passed this time"
    elif [[ ${rc} -eq 142 ]]; then
      report "  known failure ${pattern}: time limit of ${known_limit}s reached (not counted)"
    else
      report "  known failure ${pattern}: failed (not counted)"
    fi
  done
done

# a pattern that matches no test is usually left over after a rename
if [[ ${all_suites} -eq 1 ]]; then
  for pattern in ${known[@]+"${known[@]}"}; do
    [[ "${matched}" == *":${pattern}:"* ]] || report "note: no test matches the known failure ${pattern}"
  done
fi

echo
echo "Summary:"
printf '%s\n' "${summary[@]}"
if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
  { echo '```'; printf '%s\n' "${summary[@]}"; echo '```'; } >> "${GITHUB_STEP_SUMMARY}"
fi
exit ${failed}
