#!/usr/bin/env bash
# check_embedded_shell.sh -- ShellCheck the shell bodies embedded in
# heredocs inside ct/*.sh and install/*.sh (updater scripts written via
# cat > file <<'EOF' and similar), which outer-file ShellCheck never sees.
#
# Usage:
#   check_embedded_shell.sh FILE...   Lint heredocs in the given files
#                                     (lefthook passes staged files here).
#   check_embedded_shell.sh           Lint every Heretek-owned file under
#                                     ct/ and install/ (marker: the
#                                     COMMUNITY_SCRIPTS_URL default pointing
#                                     at Heretek-AI/ProxmoxVE in the first
#                                     3000 bytes, per docs/FORK.md).
#
# Extraction is line-aligned: each extracted temp file has blank lines
# everywhere except heredoc body lines, so ShellCheck line numbers map
# 1:1 back to the source file. Findings are printed in gcc format with
# the source path substituted back in.
#
# A heredoc counts as an embedded shell script when any of these hold:
#   * the redirect/tee destination basename ends in .sh, .bash or .func
#   * the destination basename contains "update" (updater convention,
#     e.g. /usr/bin/<app>-update, /opt/<app>/<app>-update.sh)
#   * the first body line is a shell shebang (bash/sh/dash/zsh, also
#     env-prefixed)
#   * it feeds bash/sh/dash inline (bash <<'EOF')
# Everything else (systemd units, JSON, SQL, Python heredocs, config
# fragments without a shebang) is skipped.
#
# ShellCheck runs with --severity=warning and these exclusions, all
# forced by the extraction method rather than by code quality:
#   SC1090  dynamic source in the mandated ct boot line (matches CI)
#   SC1128  shebang must be on first line -- impossible mid-file by design
#   SC2154  referenced-but-not-assigned: assignments inside single-quoted
#           trap strings are a known ShellCheck blind spot, and sourced
#           fragments may reference outer-scope names; the code is too
#           noisy on extracted bodies to gate on
# The repo .shellcheckrc is passed via --rcfile when present, so the
# same project-wide disables apply as to outer-file ShellCheck in CI.
#
# Limitations (line-based heuristic, by design):
#   * only the first heredoc opener on a line is recognised (none of the
#     Heretek ct/install files use more than one per line)
#   * the squiggly heredoc form (<<~) is not recognised
#   * an opener-shaped token inside a string literal can confuse the
#     scanner; real heredoc bodies are skipped correctly regardless
#   * shell fragments written to a variable-named destination without a
#     shebang (e.g. cat > "$config_file" <<EOF) are not detected
#
# Missing-tool policy (matches lefthook.yml): when shellcheck or awk is
# not installed, print a warning and skip (exit 0). Set
# LEFTHOOK_STRICT=1 to make a missing tool a hard failure.
#
# Exit status: 0 = clean (or skipped), 1 = findings or strict-mode
# missing tool, 2 = usage/environment error.

set -uo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(cd "${script_dir}/../.." && pwd)"

warn_missing() {
  echo "WARN: $1 not installed; skipping embedded-shell check."
  if [[ "${LEFTHOOK_STRICT:-0}" == "1" ]]; then
    exit 1
  fi
  exit 0
}

command -v shellcheck >/dev/null 2>&1 || warn_missing shellcheck
command -v awk >/dev/null 2>&1 || warn_missing awk

tmpdir="$(mktemp -d "${TMPDIR:-/tmp}/check-embedded-shell.XXXXXX")" || exit 2
cleanup() { rm -rf "${tmpdir}"; }
trap cleanup EXIT

manifest="${tmpdir}/manifest.tsv"
: >"${manifest}"

# --- file selection ---------------------------------------------------
declare -a files=()
if [[ $# -gt 0 ]]; then
  for f in "$@"; do
    case "${f}" in
    *.sh) files+=("${f}") ;;
    *) ;;
    esac
  done
else
  cd "${repo_root}" || exit 2
  for f in ct/*.sh install/*.sh; do
    [[ -f "${f}" ]] || continue
    # Heretek-owned only (see docs/FORK.md ownership marker).
    if head -c 3000 "${f}" | grep -q 'Heretek-AI/ProxmoxVE'; then
      files+=("${f}")
    fi
  done
fi

if [[ ${#files[@]} -eq 0 ]]; then
  echo "check_embedded_shell: no files to scan."
  exit 0
fi

# --- extraction -------------------------------------------------------
# Awk state machine (POSIX awk: no ENDFILE, no whole-array delete):
# tracks heredoc bodies line by line and, on each terminator, emits a
# line-aligned temp file plus one manifest row (temp, source, opener
# line, first body line) for every heredoc classified as shell.
awk -v tmpdir="${tmpdir}" -f /dev/stdin "${files[@]}" >"${manifest}" <<'AWKPROG'
function basename(p,   n, parts) { n = split(p, parts, "/"); return parts[n] }
function clear_body(   k) { for (k in body) delete body[k]; n_body = 0 }
function scan_token(s,   i, c, tok) {
  # Skip spaces and one optional quote, then read until whitespace
  # or a shell separator.
  i = 1
  while (substr(s, i, 1) == " " || substr(s, i, 1) == "\t") i++
  if (substr(s, i, 1) == "\"" || substr(s, i, 1) == "'") i++
  tok = ""
  while (i <= length(s)) {
    c = substr(s, i, 1)
    if (c == " " || c == "\t" || c == "\"" || c == "'" || c == ";" || c == "|" || c == "&" || c == "<" || c == ">") break
    tok = tok c
    i++
  }
  return tok
}
function extract_dest(line, hd_start, hd_len,   rest, pos, tok, after_tee) {
  rest = substr(line, 1, hd_start - 1) " " substr(line, hd_start + hd_len)
  # tee form: tee [-a] DEST <<EOF (dest is a plain argument)
  if (match(rest, /(^|[ \t;|&])tee[ \t]+/)) {
    after_tee = substr(rest, RSTART + RLENGTH)
    while (substr(after_tee, 1, 1) == "-") {
      tok = scan_token(after_tee)
      if (tok == "") break
      after_tee = substr(after_tee, length(tok) + 2)
    }
    return scan_token(after_tee)
  }
  # Redirect form: > DEST or >> DEST, either side of the << token.
  # The match consumes one token character so scan_token can read
  # the remainder of the destination.
  if (match(rest, />>?[ \t]*"?[^ \t<>]/)) {
    pos = RSTART + RLENGTH - 1
    return scan_token(substr(rest, pos + 1))
  }
  return ""
}
function is_shell_body(dest, first, opener,   b) {
  b = basename(dest)
  if (b ~ /\.sh$/ || b ~ /\.bash$/ || b ~ /\.func$/) return 1
  if (index(tolower(b), "update") > 0) return 1
  if (first ~ /^#[!]/ && first ~ /(^|[^A-Za-z0-9_])(bash|sh|dash|zsh)([^A-Za-z0-9_]|$)/) return 1
  if (inline_shell(opener)) return 1
  return 0
}
function inline_shell(opener,   seg, pos, c) {
  # True when bash/sh/dash is the heredoc's command: a << must appear
  # after the interpreter word before any | ; & separator. This keeps
  # bodies feeding an interpreter that dash's own stdin to a different
  # program (sudo bash -c 'python3 ...' <<EOF) out of the shell set.
  if (!match(opener, /(^|[ \t;|&])(bash|sh|dash)([ \t]|$)/)) return 0
  seg = substr(opener, RSTART + RLENGTH)
  for (pos = 1; pos <= length(seg); pos++) {
    c = substr(seg, pos, 1)
    if (c == "|" || c == ";" || c == "&") return 0
    if (c == "<" && substr(seg, pos + 1, 1) == "<") return 1
  }
  return 0
}
function flush(   i, tmp, first, dest) {
  if (!in_hd) return
  first = (n_body >= 1) ? body[1] : ""
  dest = extract_dest(opener_text, hd_start, hd_len)
  if (is_shell_body(dest, first, opener_text)) {
    seq++
    tmp = tmpdir "/hd" seq ".sh"
    for (i = 1; i <= opener_line; i++) print "" > tmp
    for (i = 1; i <= n_body; i++) print body[i] > tmp
    close(tmp)
    printf "%s\t%s\t%d\t%s\n", tmp, curfile, opener_line, first
  }
  in_hd = 0
  clear_body()
}
BEGIN { seq = 0; in_hd = 0; n_body = 0; curfile = "" }
{
  # New file: flush a pending unterminated heredoc from the last file.
  if (FNR == 1 && NR != 1) flush()
  if (FNR == 1) curfile = FILENAME
  line = $0
  if (in_hd) {
    cand = line
    if (hd_dash) sub(/^\t+/, "", cand)
    sub(/[ \t]+$/, "", cand)
    if (cand == hd_delim) { flush(); next }
    n_body++
    body[n_body] = line
    next
  }
  stripped = line
  sub(/^[ \t]+/, "", stripped)
  if (substr(stripped, 1, 1) == "#") next
  # Find the first heredoc opener on the line; skip herestrings (<<<).
  search_from = 1
  while (search_from <= length(line)) {
    rest = substr(line, search_from)
    if (!match(rest, /<<-?[ \t]*["']?[A-Za-z_][A-Za-z0-9_]*["']?/)) break
    cand_start = search_from + RSTART - 1
    cand_len = RLENGTH
    if (substr(line, cand_start + 2, 1) == "<") { search_from = cand_start + 3; continue }
    hd_start = cand_start
    hd_len = cand_len
    tok = substr(line, hd_start, hd_len)
    hd_dash = (substr(tok, 3, 1) == "-") ? 1 : 0
    hd_delim = tok
    sub(/^<</, "", hd_delim)
    if (hd_dash) sub(/^-/, "", hd_delim)
    sub(/^[ \t]+/, "", hd_delim)
    sub(/^["']/, "", hd_delim)
    sub(/["']$/, "", hd_delim)
    opener_text = line
    opener_line = FNR
    in_hd = 1
    clear_body()
    break
  }
}
END { flush() }
AWKPROG

# --- shellcheck each extracted body -----------------------------------
shellcheck_args=(--severity=warning --exclude="SC1090,SC1128,SC2154" --format=gcc)
if [[ -f "${repo_root}/.shellcheckrc" ]]; then
  shellcheck_args+=(--rcfile="${repo_root}/.shellcheckrc")
fi

findings=0
heredocs=0
while IFS=$'\t' read -r tmp src opener_line first_line; do
  [[ -n "${tmp}" ]] || continue
  heredocs=$((heredocs + 1))
  shell_kind="bash"
  if [[ "${first_line}" =~ (^|[^A-Za-z0-9_])(sh|dash)([^A-Za-z0-9_]|$) ]]; then
    shell_kind="sh"
  fi
  out="$(shellcheck "${shellcheck_args[@]}" --shell="${shell_kind}" "${tmp}" 2>/dev/null)" || true
  if [[ -n "${out}" ]]; then
    while IFS= read -r hit; do
      [[ -n "${hit}" ]] || continue
      findings=$((findings + 1))
      printf '%s\n' "${hit/${tmp}/${src}}"
    done <<<"${out}"
  fi
done <"${manifest}"

echo "check_embedded_shell: scanned ${#files[@]} file(s), ${heredocs} embedded shell heredoc(s), ${findings} finding(s)."
if [[ ${findings} -gt 0 ]]; then
  exit 1
fi
exit 0
