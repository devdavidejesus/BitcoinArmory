#!/usr/bin/env bash
# Runs the gtest suites, one process per suite, and fails if any of them fails.
#
#   ci/run_tests.sh <folder with the test binaries> [<suite>...]
#
# Without suite names it runs the nine suites of the autotools build, and any
# other *Tests binary in the folder; one that isn't there counts as a failure.
# Each suite runs from that folder, with a fresh HOME (and APPDATA on Windows)
# that has an empty Bitcoin Core blocks folder.
#
# A test that crashes, or prints nothing for STALL_TIME_LIMIT seconds (default
# 900), ends the process: the suite is started again with the tests that
# didn't get to run, so that one crash doesn't hide the others. All the runs
# of a suite share TEST_TIME_LIMIT seconds (default 3600). A test that failed
# runs once more on its own: it stays a failure, but the report says if it
# passed then.
#
# Tests that match a pattern in ci/known_failures.txt are left out of that
# run, then run on their own (KNOWN_TIME_LIMIT seconds each, default 900):
# they are reported, and don't fail the job as long as they only fail a check.
# A crash, a hang or an AddressSanitizer error counts as for any other test.
# A pattern followed by @linux, @macos or @windows applies only there. When it
# runs every suite, a pattern that matches no test fails the job too.
#
# The logs and summary.txt go in TEST_LOG_DIR. On GitHub, the job summary gets
# the result of each suite and the log of each failed test.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
dir="$(cd "$1" && pwd)" || exit 2
shift
limit="${TEST_TIME_LIMIT:-3600}"
known_limit="${KNOWN_TIME_LIMIT:-900}"
stall_limit="${STALL_TIME_LIMIT:-900}"
list_limit="${LIST_TIME_LIMIT:-120}"
max_runs=10
max_alone=10
logs="${TEST_LOG_DIR:-${dir}/ci-logs}"
mkdir -p "${logs}"
logs="$(cd "${logs}" && pwd)" || exit 2
: > "${logs}/summary.txt"

# ${1+"$@"}: bash 3.2 (macOS) takes an empty "$@" as unbound under set -u
suites=(${1+"$@"})
all_suites=0
if [[ ${#suites[@]} -eq 0 ]]; then
  all_suites=1
  suites=(ContainerTests UtilsTests NodeTests SignerTests WalletTests
    BIP151Tests CppBlockUtilsTests ZeroConfTests BridgeTests)
  for f in "${dir}"/*Tests "${dir}"/*Tests.exe; do
    [[ -f "${f}" && -x "${f}" ]] || continue
    name="$(basename "${f}" .exe)"
    [[ " ${suites[*]} " == *" ${name} "* ]] || suites+=("${name}")
  done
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

# each result is printed as soon as it is known (a job that runs out of time
# still shows how far it got), and again all together at the end
report() { echo "$1"; printf '%s\n' "$1" >> "${logs}/summary.txt"; }
to_summary() { # stdin to the job summary, which takes 1 MB at most
  if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
    cat >> "${GITHUB_STEP_SUMMARY}"
  else
    cat > /dev/null
  fi
}

# what a gtest log says. tr: CRLF line ends on Windows. -a: some tests print
# binary data, which the macOS tools only take with LC_ALL=C. A test's own
# output can come right before a gtest line
gtest_names() { # <gtest tag> <log>
  LC_ALL=C tr -d '\r' < "$2" | LC_ALL=C grep -aoE "\\[ *$1 *\\] [^ ,]+\\.[^ ,]+" |
    sed 's/^.*\] //'
}
# gtest got to the end, whatever the tests gave
got_to_the_end() { # <log>
  LC_ALL=C tr -d '\r' < "$1" |
    LC_ALL=C grep -aE '^\[==========\] [0-9]+ tests? from .* ran\.' > /dev/null
}
# the last lines a test wrote, up to the next one
test_log() { # <test> <log>
  LC_ALL=C tr -d '\r' < "$2" | LC_ALL=C awk -v start="[ RUN      ] $1" '
    (i = index($0, "[ RUN      ] ")) { on = (substr($0, i) == start) }
    /^\[----------\]|^\[==========\]/ { on = 0 }
    on' | LC_ALL=C cut -c1-300 | tail -n 60
}

rc=0
ended=""
run_suite() { # <suite> <log> <time limit> <gtest filter>
  # sets rc, and ended: empty, or why the process was stopped
  local suite="$1" log="$2" seconds="$3" filter="$4"
  local home pid appdata="" start=${SECONDS} size=-1 now_size quiet=${SECONDS}
  ended=""
  rc=1
  : > "${log}"
  home="$(mktemp -d)" || return
  mkdir -p "${home}/.bitcoin/blocks" "${home}/Library/Application Support/Bitcoin/blocks" \
    "${home}/Bitcoin/blocks"
  # on Windows (MSYS2) the default folders hang off APPDATA, in Windows form
  if [[ ${platform} == windows ]]; then
    appdata="$(cygpath -w "${home}")" || { echo "cygpath failed" > "${log}"; rm -rf "${home}"; return; }
  fi

  # set -m: in a process group of its own, so that what it started ends with it
  set -m
  (
    cd "${dir}" || exit 1
    [[ -z "${appdata}" ]] || export APPDATA="${appdata}"
    # MSYS2 would take a filter with : and / for a list of paths
    HOME="${home}" MSYS2_ARG_CONV_EXCL='*' exec "./${suite}" "--gtest_filter=${filter}"
  ) < /dev/null > "${log}" 2>&1 &
  pid=$!
  set +m

  while kill -0 "${pid}" 2> /dev/null; do
    sleep 1
    now_size="$(wc -c < "${log}")"
    if [[ "${now_size}" -ne "${size}" ]]; then
      size="${now_size}"
      quiet=${SECONDS}
    fi
    if [[ $((SECONDS - start)) -ge ${seconds} ]]; then
      ended="time limit of ${seconds}s reached"
    elif [[ $((SECONDS - quiet)) -ge ${stall_limit} ]]; then
      ended="stuck, no output for ${stall_limit}s"
    else
      continue
    fi
    # a Windows process may outlive the MSYS2 one that stands for it
    [[ ${platform} != windows ]] ||
      MSYS2_ARG_CONV_EXCL='*' taskkill /F /T /IM "${suite}.exe" > /dev/null 2>&1
    kill -KILL "-${pid}" 2> /dev/null || kill -KILL "${pid}" 2> /dev/null
    break
  done
  wait "${pid}" 2> /dev/null
  rc=$?
  rm -rf "${home}"
}

how_it_ended() {
  if [[ -n "${ended}" ]]; then
    echo "${ended}"
  elif [[ ${rc} -gt 128 && ${rc} -lt 192 ]]; then
    echo "ended by signal $((rc - 128))"
  else
    echo "exit code ${rc}"
  fi
}

failed=0
matched=":"
for suite in "${suites[@]}"; do
  if [[ ! -x "${dir}/${suite}" && ! -x "${dir}/${suite}.exe" ]]; then
    failed=1
    report "${suite}: FAILED, not built"
    echo "- :x: **${suite}**: not built" | to_summary
    continue
  fi

  start=${SECONDS}
  runs=0
  passed=0
  skipped=0
  skip="${exclude}"
  # a line per failure, "<test>|<log>|<what happened>"
  bad="${logs}/.bad"
  other=()
  : > "${bad}"
  while :; do
    runs=$((runs + 1))
    log="${logs}/${suite}.log"
    [[ ${runs} -eq 1 ]] || log="${logs}/${suite}-run${runs}.log"
    run_suite "${suite}" "${log}" $((limit - SECONDS + start)) "*${skip:+-${skip}}"
    passed=$((passed + $(gtest_names OK "${log}" | wc -l)))
    skipped=$((skipped + $(gtest_names SKIPPED "${log}" | sort -u | wc -l)))
    fails="$(gtest_names FAILED "${log}" | sort -u)"
    for test in ${fails}; do
      echo "${test}|${log}|failed" >> "${bad}"
    done

    if got_to_the_end "${log}"; then
      if [[ ${rc} -ne 0 && -z "${fails}" ]]; then
        other+=("$(how_it_ended) after the last test")
      elif [[ -z "${fails}" ]] && LC_ALL=C grep -a 'ERROR: AddressSanitizer' "${log}" > /dev/null; then
        # in a process the test started: the test can pass all the same
        other+=("AddressSanitizer error, see ${log##*/}")
      fi
      break
    fi

    last="$(gtest_names RUN "${log}" | tail -n 1)"
    if [[ -z "${last}" ]]; then
      other+=("$(how_it_ended) before the first test")
      break
    fi
    # a test that failed first and crashed then is there already
    [[ $'\n'"${fails}"$'\n' == *$'\n'"${last}"$'\n'* ]] ||
      echo "${last}|${log}|$(how_it_ended)" >> "${bad}"
    if [[ ${runs} -ge ${max_runs} || $((SECONDS - start)) -ge ${limit} ]]; then
      other+=("gave up after run ${runs}, the tests after ${last} didn't run")
      break
    fi
    skip+="${skip:+:}$(gtest_names RUN "${log}" | tr '\n' ':')"
    skip="${skip%:}"
  done
  if [[ ${passed} -eq 0 && ! -s "${bad}" && ${#other[@]} -eq 0 ]]; then
    other+=("no test ran")
  fi

  count="$(wc -l < "${bad}" | tr -d ' ')"
  counts="${passed} passed"
  [[ ${skipped} -eq 0 ]] || counts+=", ${skipped} skipped"
  if [[ ${count} -eq 0 && ${#other[@]} -eq 0 ]]; then
    report "${suite}: ${counts} ($((SECONDS - start))s)"
    echo "- :white_check_mark: **${suite}**: ${counts} ($((SECONDS - start))s)" | to_summary
  else
    failed=1
    report "${suite}: FAILED, ${counts}, ${count} failed ($((SECONDS - start))s)"
    echo "- :x: **${suite}**: ${counts}, ${count} failed ($((SECONDS - start))s)" | to_summary
    for what in ${other[@]+"${other[@]}"}; do
      report "  ${what}"
      echo "  - ${what}" | to_summary
      [[ -z "${GITHUB_ACTIONS:-}" ]] || echo "::error title=${suite}::${what}"
    done
    alone=0
    while IFS='|' read -r test log what; do
      alone=$((alone + 1))
      if [[ ${alone} -le ${max_alone} ]]; then
        run_suite "${suite}" "${logs}/${suite}-alone-${test//[^A-Za-z0-9_]/_}.log" \
          "${known_limit}" "${test}"
        if [[ ${rc} -eq 0 ]]; then
          what+="; passes on its own"
        else
          what+="; on its own too ($(how_it_ended))"
        fi
      fi
      report "  ${test}: ${what}"
      {
        printf '  - `%s`: %s\n\n' "${test}" "${what}"
        printf '    <details><summary>log</summary>\n\n    ~~~\n'
        test_log "${test}" "${log}" | sed 's/^/    /'
        printf '    ~~~\n    </details>\n\n'
      } | to_summary
      if [[ -n "${GITHUB_ACTIONS:-}" ]]; then
        echo "::error title=${suite}::${test}: ${what}"
        echo "::group::log of ${test}"
      fi
      # ::stop-commands: a log line can't pass for a workflow command
      [[ -z "${GITHUB_ACTIONS:-}" ]] || echo "::stop-commands::testlog"
      test_log "${test}" "${log}"
      [[ -z "${GITHUB_ACTIONS:-}" ]] || printf '::testlog::\n::endgroup::\n'
    done < "${bad}"
  fi

  # the known failures that are in this suite, on their own
  for pattern in ${known[@]+"${known[@]}"}; do
    klog="${logs}/${suite}-known-${pattern//[^A-Za-z0-9_]/_}.log"
    counted=1
    list="$(cd "${dir}" && HOME=/nonexistent perl -e 'alarm shift @ARGV; exec @ARGV or exit 127' \
      "${list_limit}" "./${suite}" --gtest_filter="${pattern}" --gtest_list_tests 2> "${klog}")"
    rc=$?
    ended=""
    [[ ${rc} -ne 142 ]] || ended="time limit of ${list_limit}s reached"
    if [[ ${rc} -ne 0 ]]; then
      # not knowing whether the test is in there isn't the same as it not being
      what="listing the tests failed, $(how_it_ended)"
    elif ! printf '%s\n' "${list}" | grep '^  ' > /dev/null; then
      rm -f "${klog}"
      continue
    else
      run_suite "${suite}" "${klog}" "${known_limit}" "${pattern}"
      if LC_ALL=C grep -a 'ERROR: AddressSanitizer' "${klog}" > /dev/null; then
        # a memory error is never the known failure
        what="AddressSanitizer error"
      elif ! got_to_the_end "${klog}"; then
        what="$(how_it_ended) before the end"
      elif [[ ${rc} -eq 0 && -n "$(gtest_names OK "${klog}")" ]]; then
        what="passed this time"
        counted=0
      elif [[ ${rc} -eq 0 && -n "$(gtest_names SKIPPED "${klog}")" ]]; then
        what="skipped"
        counted=0
      elif [[ ${rc} -eq 1 && -n "$(gtest_names FAILED "${klog}")" ]]; then
        # 1 is what gtest gives when a check failed
        what="failed (not counted)"
        counted=0
      else
        what="$(how_it_ended) after the last test"
      fi
    fi
    matched+="${pattern}:"
    if [[ ${counted} -eq 1 ]]; then
      failed=1
      what="FAILED, ${what}, see ${klog##*/}"
      [[ -z "${GITHUB_ACTIONS:-}" ]] || echo "::error title=${suite}::${pattern}: ${what}"
    fi
    report "  known failure ${pattern}: ${what}"
    echo "  - known failure \`${pattern}\`: ${what}" | to_summary
  done
done
rm -f "${logs}/.bad"

# a pattern that matches no test is usually left over after a rename, or the
# listing came out empty: either way nobody knows how that test does
if [[ ${all_suites} -eq 1 ]]; then
  for pattern in ${known[@]+"${known[@]}"}; do
    [[ "${matched}" == *":${pattern}:"* ]] && continue
    failed=1
    report "known failure ${pattern}: FAILED, no test matches it"
    echo "- :x: known failure \`${pattern}\`: no test matches it" | to_summary
  done
fi

echo
echo "Summary:"
cat "${logs}/summary.txt"
exit ${failed}
