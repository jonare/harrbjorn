#!/usr/bin/env bash
# tests/podman-log.sh — read the call log tests/fake-podman writes.
#
# Source after tests/lib.sh, with PLOG set to the log (FAKE_PODMAN_LOG).
# Calls are compared argument by argument, so the order of options and
# spaces inside an argument (paths) never matter. Every *_RE is an extended
# regex matched against a whole argument.
#
#   find_call ARR [--first] SUBCMD [OPT VALUE_RE]...
#                       fill ARR with the arguments of the last (--first:
#                       the first) call whose first argument is SUBCMD and
#                       that has every OPT directly followed by a value
#                       matching VALUE_RE. CALL_AT is its position (1-based).
#                       Fails, with ARR empty, when there is none.
#   run_args ARR NAME_RE
#                       find_call ARR run --name NAME_RE
#   has_call RE...      some call starts with arguments matching RE...;
#                       CALL_AT is the first such call
#   any_arg RE          some argument of some call matches RE
#   has_opt ARR OPT VALUE_RE
#                       OPT is directly followed by a matching value
#   has_arg ARR RE      some argument matches RE
#   has_tail ARR ARG... ARR ends with exactly ARG...
#   count_arg ARR RE    how many arguments match RE
#   opt_value ARR OPT VALUE_RE
#                       print the first value of OPT that matches
#   podman_calls        every call on one line, arguments %q-quoted
#
# Assertions that show the arguments when they fail:
#   assert_opt / assert_no_opt   LABEL ARR OPT VALUE_RE
#   assert_arg / assert_no_arg   LABEL ARR RE
#   assert_tail                  LABEL ARR ARG...
#   assert_call / assert_no_call LABEL RE...

# _plog_load — the calls in $PLOG as the global arrays _PC1, _PC2, ...;
# _PC_N is their count.
_plog_load() {
  local _v _n _i _a _k=0
  for _v in "${!_PC@}"; do unset "$_v"; done
  if [[ -f "$PLOG" ]]; then
    while IFS= read -r -d '' _n; do
      _k=$((_k + 1))
      declare -ga "_PC$_k=()"
      local -n _pc="_PC$_k"
      for (( _i = 0; _i < _n; _i++ )); do IFS= read -r -d '' _a; _pc+=("$_a"); done
      unset -n _pc
    done < "$PLOG"
  fi
  _PC_N=$_k
}

has_opt() {
  local -n _ho="$1"; local _i
  for (( _i = 0; _i + 1 < ${#_ho[@]}; _i++ )); do
    [[ "${_ho[_i]}" == "$2" && "${_ho[_i+1]}" =~ ^($3)$ ]] && return 0
  done
  return 1
}

has_arg() {
  local -n _ha="$1"; local _a
  for _a in ${_ha[@]+"${_ha[@]}"}; do [[ "$_a" =~ ^($2)$ ]] && return 0; done
  return 1
}

has_tail() {
  local -n _ht="$1"; shift
  local _off=$(( ${#_ht[@]} - $# )) _i
  (( _off >= 0 )) || return 1
  for (( _i = 0; _i < $#; _i++ )); do
    [[ "${_ht[_off+_i]}" == "${@:_i+1:1}" ]] || return 1
  done
}

count_arg() {
  local -n _ca="$1"; local _a _c=0
  for _a in ${_ca[@]+"${_ca[@]}"}; do [[ "$_a" =~ ^($2)$ ]] && _c=$((_c + 1)); done
  echo "$_c"
}

opt_value() {
  local -n _ov="$1"; local _i
  for (( _i = 0; _i + 1 < ${#_ov[@]}; _i++ )); do
    if [[ "${_ov[_i]}" == "$2" && "${_ov[_i+1]}" =~ ^($3)$ ]]; then
      printf '%s\n' "${_ov[_i+1]}"; return 0
    fi
  done
  return 1
}

find_call() {
  local -n _fc_out="$1"; shift
  local _first=0 _k _j _hit
  if [[ "${1:-}" == --first ]]; then _first=1; shift; fi
  local _sub="$1"; shift
  _fc_out=() CALL_AT=""
  _plog_load
  for (( _k = 1; _k <= _PC_N; _k++ )); do
    local -n _c="_PC$_k"
    _hit=0
    if [[ "${_c[0]:-}" == "$_sub" ]]; then
      _hit=1
      for (( _j = 1; _j < $#; _j += 2 )); do
        has_opt "_PC$_k" "${@:_j:1}" "${@:_j+1:1}" || { _hit=0; break; }
      done
    fi
    if (( _hit )); then
      _fc_out=("${_c[@]}") CALL_AT="$_k"
      unset -n _c
      (( _first )) && break
    else
      unset -n _c
    fi
  done
  [[ -n "$CALL_AT" ]]
}

run_args() { find_call "$1" run --name "$2"; }

has_call() {
  local _k _j _hit
  CALL_AT=""
  _plog_load
  for (( _k = 1; _k <= _PC_N; _k++ )); do
    local -n _c="_PC$_k"
    _hit=1
    for (( _j = 0; _j < $#; _j++ )); do
      if (( _j >= ${#_c[@]} )) || [[ ! "${_c[_j]}" =~ ^(${@:_j+1:1})$ ]]; then _hit=0; break; fi
    done
    unset -n _c
    if (( _hit )); then CALL_AT="$_k"; return 0; fi
  done
  return 1
}

any_arg() {
  local _k
  _plog_load
  for (( _k = 1; _k <= _PC_N; _k++ )); do has_arg "_PC$_k" "$1" && return 0; done
  return 1
}

podman_calls() {
  local _k
  _plog_load
  for (( _k = 1; _k <= _PC_N; _k++ )); do
    local -n _c="_PC$_k"
    printf '%q ' "${_c[@]}"; echo
    unset -n _c
  done
}

_argv() { local -n _av="$1"; if (( ${#_av[@]} )); then printf '%q ' "${_av[@]}"; else echo '<no such call>'; fi; }

assert_opt()    { if has_opt "$2" "$3" "$4"; then ok "$1"; else bad "$1" "no $3 $4 in: $(_argv "$2")"; fi; }
assert_no_opt() { if has_opt "$2" "$3" "$4"; then bad "$1" "$3 $4 in: $(_argv "$2")"; else ok "$1"; fi; }
assert_arg()    { if has_arg "$2" "$3"; then ok "$1"; else bad "$1" "no $3 in: $(_argv "$2")"; fi; }
assert_no_arg() { if has_arg "$2" "$3"; then bad "$1" "$3 in: $(_argv "$2")"; else ok "$1"; fi; }
assert_tail()   { local _l="$1" _a="$2"; shift 2; if has_tail "$_a" "$@"; then ok "$_l"; else bad "$_l" "does not end with $*: $(_argv "$_a")"; fi; }
assert_call()   { local _l="$1"; shift; if has_call "$@"; then ok "$_l"; else bad "$_l" "no call $*; calls: $(podman_calls | cut -c1-120 | tr '\n' '|')"; fi; }
assert_no_call() { local _l="$1"; shift; if has_call "$@"; then bad "$_l" "call $*: $(podman_calls | sed -n "${CALL_AT}p")"; else ok "$_l"; fi; }
