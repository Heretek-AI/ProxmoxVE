#!/usr/bin/env bash
# check_sonar_patterns.sh -- fast grep-class approximations of four
# SonarQube shell rules, run from lefthook so findings land at commit
# time instead of in the asynchronous SonarCloud scan. These are
# heuristics, not the Sonar analyzer: they are tuned to reproduce the
# current tree exactly (see the allowlist) and to catch new instances
# of each pattern.
#
# Usage:
#   check_sonar_patterns.sh FILE...   Check the given files
#                                     (lefthook passes staged files).
#   check_sonar_patterns.sh           Check every Heretek-owned file
#                                     under ct/ and install/ (same
#                                     ownership marker as
#                                     check_embedded_shell.sh) plus all
#                                     frontend JSON.
#   SONAR_PATTERNS_ALLOWLIST=PATH     Use an alternate allowlist file
#                                     (tests).
#   SONAR_PATTERNS_NO_STAGED_DIFF=1   Skip the staged-diff guard (tests).
#
# Rules (line-based):
#   S5332  An http:// URL whose host is a literal public host name or
#          address. Exempt hosts: loopback (127.*, localhost,
#          *.localhost, [::1]), shell variables and printf formats
#          anywhere in the host token, <placeholder> hosts, single-
#          label hosts (docker-compose service names), RFC1918
#          addresses, mDNS .local names, the 0.0.0.0 bind address, and
#          pure shell comment lines. Applies to .sh and .json.
#   S6506  A curl line fetching a literal external https:// URL
#          without protocol restriction. Exempt when the line carries
#          --proto (including --proto-redir), the CURL_HTTPS_PROTO
#          const, a *CURL*OPTS array expansion, command is the
#          _cs_curl_https helper, the URL host is a variable or
#          loopback, the https:// sits in a ${VAR:-https://...}
#          default (the mandated boot-line form), or the line is a
#          pure shell comment. Applies to .sh only.
#   S131   A case statement (outer shell code, heredoc bodies skipped)
#          with no star-default arm before its esac. One-line cases
#          (case x in a) ... ;; esac) are out of scope for the
#          line-based heuristic. Applies to .sh only.
#   S7689  A shell comment line (first non-whitespace character is #)
#          containing a backtick, unless the line mentions shellcheck.
#          Applies to .sh only.
#   FORBIDDEN (staged diff only)
#          Added lines in the git index containing the suppression
#          markers NOSONAR, @ts-ignore, .skip( or xit(. The checker
#          scripts, their allowlist and their unit test are exempt by
#          path because they must name the patterns to test for them.
#
# Allowlist: heretek/scripts/check_sonar_patterns.allowlist, tab
# separated: RULE <TAB> PATH-GLOB <TAB> CONTENT-REGEX <TAB>
# JUSTIFICATION. A finding is suppressed when an entry with the same
# rule exists whose glob matches the repo-relative path and whose
# regex matches the flagged line content (for S131, the case line).
# Entries without a justification never suppress. The allowlist
# grandfathers pre-existing violations; new code is always checked.
#
# Missing-tool policy (matches lefthook.yml): awk is required; when it
# is absent, warn and skip (exit 0). LEFTHOOK_STRICT=1 makes that a
# hard failure. Without git the staged-diff guard is skipped with a
# warning; the file rules still run.
#
# Exit status: 0 = clean (or skipped), 1 = unallowlisted findings,
# 2 = usage/environment error.

set -uo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(cd "${script_dir}/../.." && pwd)"
allowlist="${SONAR_PATTERNS_ALLOWLIST:-${script_dir}/check_sonar_patterns.allowlist}"

warn_missing() {
  echo "WARN: $1 not installed; skipping Sonar-pattern check."
  if [[ "${LEFTHOOK_STRICT:-0}" == "1" ]]; then
    exit 1
  fi
  exit 0
}

command -v awk >/dev/null 2>&1 || warn_missing awk

tmpdir="$(mktemp -d "${TMPDIR:-/tmp}/check-sonar-patterns.XXXXXX")" || exit 2
cleanup() { rm -rf "${tmpdir}"; }
trap cleanup EXIT

# --- file selection ---------------------------------------------------
declare -a files=()
if [[ $# -gt 0 ]]; then
  # File rules apply to shell and JSON only; other staged files still
  # get the staged-diff guard below, so do not exit early on them.
  for f in "$@"; do
    case "${f}" in
    *.sh | *.json) files+=("${f}") ;;
    *) ;;
    esac
  done
else
  cd "${repo_root}" || exit 2
  for f in ct/*.sh install/*.sh; do
    [[ -f "${f}" ]] || continue
    if head -c 3000 "${f}" | grep -q 'Heretek-AI/ProxmoxVE'; then
      files+=("${f}")
    fi
  done
  while IFS= read -r jf; do
    files+=("${jf}")
  done < <(find frontend -name '*.json' -type f 2>/dev/null | sort)
fi

# --- scan -------------------------------------------------------------
findings_tsv="${tmpdir}/findings.tsv"
: >"${findings_tsv}"
if [[ ${#files[@]} -gt 0 ]]; then
  awk -f /dev/stdin "${files[@]}" >>"${findings_tsv}" <<'AWKSCAN'
function lstrip(s) { sub(/^[ \t]+/, "", s); return s }
function emit(rule, path, lno, content,   c) {
  c = content
  gsub(/\t/, " ", c)
  printf "%s\t%s\t%d\t%s\n", rule, path, lno, c
}
function host_token_after(s, pos,   after) {
  after = substr(s, pos)
  if (match(after, /^[A-Za-z0-9._%:\[\]${}<>-]+/)) return substr(after, 1, RLENGTH)
  return ""
}
function host_name(tok) {
  if (substr(tok, 1, 1) == "[") {
    bp = index(tok, "]")
    if (bp > 0) return substr(tok, 1, bp)
    return tok
  }
  sub(/:.*$/, "", tok)
  return tok
}
function is_loopback(h,   hl) {
  hl = tolower(h)
  return (hl == "localhost" || hl ~ /\.localhost$/ || hl ~ /^127\./ || hl == "[::1]" || hl == "::1")
}
function is_private_ip(h) {
  return (h ~ /^10\.[0-9]+\.[0-9]+\.[0-9]+$/ || h ~ /^192\.168\.[0-9]+\.[0-9]+$/ || h ~ /^172\.(1[6-9]|2[0-9]|3[01])\.[0-9]+\.[0-9]+$/)
}
function token_has_meta(tok) {
  return (index(tok, "$") > 0 || index(tok, "<") > 0 || index(tok, ">") > 0 || index(tok, "%") > 0)
}
function check_s5332(line, path, lno, is_comment,   rest, off, p, tok, h) {
  rest = line
  off = 0
  while (1) {
    p = index(rest, "http://")
    if (p == 0) break
    tok = host_token_after(rest, p + 7)
    h = host_name(tok)
    if (!is_comment && h != "" && !token_has_meta(tok) && !is_loopback(h) && index(h, ".") > 0 && h != "0.0.0.0" && h !~ /\.local$/ && !is_private_ip(h)) {
      emit("S5332", path, lno, line)
    }
    off += p + 6
    rest = substr(rest, p + 7)
    if (rest == "") break
  }
}
function check_s6506(line, path, lno,   rest, off, p, tok, h, occ_pos) {
  if (line !~ /(^|[^A-Za-z0-9_])curl([^A-Za-z0-9_]|$)/) return
  if (index(line, "--proto") > 0) return
  if (index(line, "CURL_HTTPS_PROTO") > 0) return
  if (index(line, "_cs_curl_https") > 0) return
  if (match(line, /\$\{[A-Za-z0-9_]*CURL[A-Za-z0-9_]*\[@\]\}/)) return
  rest = line
  off = 0
  while (1) {
    p = index(rest, "https://")
    if (p == 0) break
    occ_pos = off + p
    tok = host_token_after(rest, p + 8)
    h = host_name(tok)
    if (substr(line, occ_pos - 2, 2) != ":-" && h != "" && !token_has_meta(tok) && !is_loopback(h)) {
      emit("S6506", path, lno, line)
      return
    }
    off += p + 7
    rest = substr(rest, p + 8)
    if (rest == "") break
  }
}
function flush_cases(   d) {
  for (d = depth; d >= 1; d--) {
    if (!case_hasdef[d]) emit("S131", curfile, case_no[d], case_line[d])
  }
  depth = 0
}
function reset_file() {
  in_hd = 0
  hd_delim = ""
  depth = 0
  cur_is_sh = (FILENAME ~ /\.sh$/)
  cur_is_json = (FILENAME ~ /\.json$/)
  curfile = FILENAME
}
BEGIN { depth = 0; in_hd = 0 }
{
  if (FNR == 1 && NR != 1) flush_cases()
  if (FNR == 1) reset_file()
  line = $0
  if (!cur_is_sh && !cur_is_json) next
  stripped = lstrip(line)
  is_comment = (cur_is_sh && substr(stripped, 1, 1) == "#")
  check_s5332(line, FILENAME, FNR, is_comment)
  if (cur_is_json) next
  if (!is_comment) check_s6506(line, FILENAME, FNR)
  if (is_comment && index(line, "`") > 0 && index(line, "shellcheck") == 0) {
    emit("S7689", FILENAME, FNR, line)
  }
  # S131: heredoc bodies are skipped for case tracking.
  if (in_hd) {
    cand = line
    if (hd_dash) sub(/^\t+/, "", cand)
    sub(/[ \t]+$/, "", cand)
    if (cand == hd_delim) in_hd = 0
    next
  }
  if (is_comment) next
  # Heredoc opener? (first per line; herestrings skipped)
  search_from = 1
  found_hd = 0
  while (search_from <= length(line)) {
    rest = substr(line, search_from)
    if (!match(rest, /<<-?[ \t]*["']?[A-Za-z_][A-Za-z0-9_]*["']?/)) break
    s_pos = search_from + RSTART - 1
    s_len = RLENGTH
    if (substr(line, s_pos + 2, 1) == "<") { search_from = s_pos + 3; continue }
    tok = substr(line, s_pos, s_len)
    hd_dash = (substr(tok, 3, 1) == "-") ? 1 : 0
    hd_delim = tok
    sub(/^<</, "", hd_delim)
    if (hd_dash) sub(/^-/, "", hd_delim)
    sub(/^[ \t]+/, "", hd_delim)
    sub(/^["']/, "", hd_delim)
    sub(/["']$/, "", hd_delim)
    in_hd = 1
    found_hd = 1
    break
  }
  if (found_hd) next
  if (line ~ /(^|[^A-Za-z0-9_])case([^A-Za-z0-9_]|$)/ && line ~ /[^A-Za-z0-9_]in[ \t]*(#.*)?$/) {
    depth++
    case_line[depth] = line
    case_no[depth] = FNR
    case_hasdef[depth] = 0
  }
  if (depth > 0 && stripped ~ /^(\*|.*\|[ \t]*\*)[ \t]*\)/) case_hasdef[depth] = 1
  if (depth > 0 && stripped ~ /^esac([^A-Za-z0-9_]|$)/) {
    if (!case_hasdef[depth]) emit("S131", FILENAME, case_no[depth], case_line[depth])
    depth--
  }
}
END { flush_cases() }
AWKSCAN
fi

# --- allowlist filter ---------------------------------------------------
if [[ -f "${allowlist}" ]]; then
  allowlist_arg="${allowlist}"
else
  echo "WARN: allowlist not found (${allowlist}); treating it as empty." >&2
  allowlist_arg="/dev/null"
fi

unallowed_tsv="${tmpdir}/unallowed.tsv"
awk -f /dev/stdin -F '\t' "${allowlist_arg}" "${findings_tsv}" >"${unallowed_tsv}" <<'AWKFILT'
function glob_to_regex(glob,   re, i, c) {
  re = "^"
  for (i = 1; i <= length(glob); i++) {
    c = substr(glob, i, 1)
    if (c == "*") re = re ".*"
    else if (c == "?") re = re "."
    else if (index(".^$+()[]{}|\\", c) > 0) re = re "\\" c
    else re = re c
  }
  return re "$"
}
BEGIN { na = 0; bad_entries = 0 }
FILENAME == ARGV[1] {
  if ($0 ~ /^#/) next
  if ($0 ~ /^[ \t]*$/) next
  if (NF < 4 || $4 == "") { bad_entries++; next }
  na++
  a_rule[na] = $1
  a_pathre[na] = glob_to_regex($2)
  a_re[na] = $3
  next
}
{
  allowed = 0
  for (i = 1; i <= na; i++) {
    if (a_rule[i] == $1 && $2 ~ a_pathre[i] && $4 ~ a_re[i]) { allowed = 1; break }
  }
  if (!allowed) print $0
}
END { if (bad_entries > 0) printf "WARN: %d allowlist entries without justification ignored.\n", bad_entries > "/dev/stderr" }
AWKFILT

# --- staged-diff forbidden additions ------------------------------------
forbidden_tsv="${tmpdir}/forbidden.tsv"
: >"${forbidden_tsv}"
if [[ "${SONAR_PATTERNS_NO_STAGED_DIFF:-0}" != "1" ]]; then
  if command -v git >/dev/null 2>&1 && git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    git diff --cached -U0 --no-color >"${tmpdir}/staged.diff" 2>/dev/null || true
    awk -f /dev/stdin "${tmpdir}/staged.diff" >"${forbidden_tsv}" <<'AWKDIFF'
function emit_forbidden(path, content) {
  printf "FORBIDDEN\t%s\t0\t%s\n", path, content
}
BEGIN { cur = "" }
{
  if ($0 ~ /^\+\+\+ b\//) {
    cur = substr($0, 7)
    next
  }
  if ($0 !~ /^\+[^+]/) next
  if (cur == "heretek/scripts/check_sonar_patterns.sh" || cur == "heretek/scripts/check_embedded_shell.sh" || cur == "heretek/scripts/check_sonar_patterns.allowlist" || cur == "tests/heretek/test_shiftleft_guards.py") next
  content = substr($0, 2)
  if (index(content, "NOSONAR") > 0 || index(content, "@ts-ignore") > 0 || index(content, ".skip(") > 0 || index(content, "xit(") > 0) {
    emit_forbidden(cur, content)
  }
}
AWKDIFF
  else
    echo "WARN: git unavailable or not in a work tree; skipping staged-diff guard." >&2
  fi
fi

# --- report ---------------------------------------------------------------
total_findings="$(wc -l <"${findings_tsv}" | tr -d ' ')"
unallowed="$(wc -l <"${unallowed_tsv}" | tr -d ' ')"
forbidden="$(wc -l <"${forbidden_tsv}" | tr -d ' ')"
allowlisted=$((total_findings - unallowed))

fail=0
if [[ ${unallowed} -gt 0 ]]; then
  fail=1
  while IFS=$'\t' read -r rule path lno content; do
    printf '%s:%s: %s: %s\n' "${path}" "${lno}" "${rule}" "${content}"
  done <"${unallowed_tsv}"
fi
if [[ ${forbidden} -gt 0 ]]; then
  fail=1
  while IFS=$'\t' read -r rule path lno content; do
    printf '%s: staged addition matches a forbidden suppression marker: %s\n' "${path}" "${content}"
  done <"${forbidden_tsv}"
  echo "Remove the suppression marker instead of silencing the finding." >&2
fi

echo "check_sonar_patterns: scanned ${#files[@]} file(s); ${unallowed} unallowlisted finding(s), ${allowlisted} allowlisted, ${forbidden} forbidden staged addition(s)."
exit ${fail}
