# lib/workdir.sh — the workdir: the guard, the mounts per --work mode (and
# the --ro directories) and what comes out afterwards (the overlay's patch,
# /out). Sourced by lib/sandbox.sh.

# ----------------------------------------------------------------- guard
# _sbx_refused_dir DIR HOME_DIR REPO_DIR — why the sandbox must not see DIR
# (physical path), or nothing: it is / or $HOME or a parent of it, or it
# contains the harrbjorn repo (lib/, .env with the model key, .sandbox/ with
# other sessions' HOMEs and audit logs) or lies inside it.
_sbx_refused_dir() {
  local d="$1" home repo
  home="$(realpath -m -- "$2")"
  repo="$(realpath -m -- "$3")"
  if [[ "$d" == / ]]; then
    echo "it is the filesystem root"
  elif _sbx_under "$home" "$d"; then
    echo "it is \$HOME or a parent of it ($home)"
  elif _sbx_under "$repo" "$d"; then
    echo "it contains the harrbjorn repo ($repo)"
  elif _sbx_under "$d" "$repo"; then
    echo "it is inside the harrbjorn repo ($repo)"
  fi
}

# sbx_check_workdir WORKDIR HOME_DIR REPO_DIR — refuse a workdir that would
# give the sandbox (read or, with --work rw, write) access to something the
# host runs or trusts (_sbx_refused_dir). Compared on physical paths.
sbx_check_workdir() {
  local why
  why="$(_sbx_refused_dir "$(realpath -m -- "$1")" "$2" "$3")"
  if [[ -n "$why" ]]; then
    echo "error: refusing workdir $1: $why. The workdir is the sandbox's view of the host (and writable with --work rw); pick a project directory instead." >&2
    return 1
  fi
}

# sbx_ro_dir DIR HOME_DIR REPO_DIR — DIR's physical path, for --ro: the
# sandbox reads everything below it, so it is refused like the workdir
# (_sbx_refused_dir), and when its path has ':' (podman -v splits on it) or
# a newline (.caps is one capability per line). Fails, said on stderr.
sbx_ro_dir() {
  local p why=""
  if [[ ! -d "$1" ]]; then
    echo "error: --ro: $1 is not a directory" >&2
    return 1
  fi
  p="$(realpath -e -- "$1")" || return 1
  if [[ "$p" == *[:$'\n']* ]]; then why="':' or a newline in its path"
  else why="$(_sbx_refused_dir "$p" "$2" "$3")"
  fi
  if [[ -n "$why" ]]; then
    echo "error: --ro: refusing $1: $why. The sandbox can read everything below it; pick a project directory instead." >&2
    return 1
  fi
  printf '%s\n' "$p"
}

# ------------------------------------------------------- mounts (--work)
# sbx_mount_args WORK WORKDIR OVL OUT [COVERED...] — the sandbox's mounts
# of WORKDIR for --work WORK, NUL-separated. OVL is the session's overlay
# directory (overlay), OUT its /out (ro, none); sbx_prepare_home creates
# them. COVERED are the .git entries rw mounts read-only (sbx_git_covered,
# relative to WORKDIR).
#  overlay (default) — /work is an overlay over the workdir with a
#    per-session upperdir: the host's workdir (and .git) is never written or
#    relabeled during the session; the changes come out as a patch afterwards
#    (sbx_overlay_finish).
#  ro / none — the workdir read-only at /work, or not mounted at all (an
#    empty read-only tmpfs instead: podman refuses `-w /work` with nothing
#    mounted there); the agent's way out is a writable /out per session
#    (shown afterwards by sbx_out_finish).
#  rw — the workdir is rw, but its existing .git entries (top-level and
#    nested, directories and files) are mounted read-only on top: git
#    config (core.fsmonitor, core.hooksPath, ...) and hooks written by the
#    agent would run on the HOST at the next git command there — many shell
#    prompts run `git status` on cd. A .git the agent creates is live on
#    the host at once; it is dealt with after the session (sbx_new_git).
#    The entries are found before the session; a concurrent rw session on
#    the same workdir could swap one for a symlink before podman mounts it
#    (the bind mount follows it).
#  rw+git — rw without the .git cover, and nothing afterwards.
sbx_mount_args() {
  local work="$1" wd="$2" ovl="$3" out="$4" a=() rel
  shift 4
  case "$work" in
    overlay) a=(-v "$wd:/work:O,upperdir=$ovl/up,workdir=$ovl/wk") ;;
    ro)      a=(-v "$wd:/work:ro,z" -v "$out:/out:z") ;;
    none)    a=(--tmpfs /work:ro,size=1m,mode=0555 -v "$out:/out:z") ;;
    rw|rw+git)
      a=(-v "$wd:/work:z")
      if [[ "$work" == rw ]]; then
        for rel in "$@"; do a+=(-v "$wd/$rel:/work/$rel:ro"); done
      fi
      ;;
  esac
  printf '%s\0' "${a[@]}"
}

# sbx_ro_mount_args DIR... — each --ro DIR (sbx_ro_dir) at /ro/<its name>,
# NUL-separated: mounted as the workdir is with --work ro (read-only, and
# relabeled on SELinux hosts, where the sandbox cannot read it otherwise).
# The path is resolved before the session; a concurrent rw session whose
# workdir holds it could swap it for a symlink before podman mounts it (the
# bind mount follows it), as with the .git entries (sbx_mount_args).
sbx_ro_mount_args() {
  local d
  for d in "$@"; do printf '%s\0' -v "$d:/ro/${d##*/}:ro,z"; done
}

# ------------------------------------------- .git entries (rw, /out)
# git on the host uses the nearest .git above the directory it runs in and
# runs that repository's config (core.fsmonitor, core.hooksPath, ...) and
# hooks; shell prompts and IDEs run git on their own. A .git the agent
# writes anywhere in the host's files is code the host runs. Nothing
# during the session can stop the agent creating one (it is root in its
# own kernel, and a mount cannot deny a name), so --work rw covers the
# existing ones read-only and the new ones are dealt with afterwards.

# sbx_git_entries DIR — every .git entry below DIR (DIR's own .git
# included, of any type), as paths relative to DIR, sorted, NUL-separated.
# Nothing inside a .git; find does not follow links.
sbx_git_entries() {
  find "$1" -mindepth 1 -name .git -prune -printf '%P\0' 2>/dev/null | LC_ALL=C sort -z
}

# sbx_git_covered DIR — the .git entries below DIR that --work rw mounts
# read-only: directories and files (sbx_git_entries). A symlink (a bind
# mount follows it) or a path with ':' (podman -v splits on it) is not
# covered: said on stderr, and dealt with afterwards like a new one.
sbx_git_covered() {
  local rel why
  while IFS= read -r -d '' rel; do
    why=""
    if [[ -L "$1/$rel" ]]; then why="a symlink"
    elif [[ "$rel" == *:* ]]; then why="':' in its path"
    elif [[ ! -d "$1/$rel" && ! -f "$1/$rel" ]]; then why="not a directory or file"
    fi
    if [[ -n "$why" ]]; then
      printf 'warn: git: %s is not read-only in the sandbox (%s)\n' "$(sbx_visible "$1/$rel")" "$why" >&2
    else
      printf '%s\0' "$rel"
    fi
  done < <(sbx_git_entries "$1")
}

# sbx_new_git DIR TAG [KNOWN...] — after the session: every .git entry
# below DIR (any type) that is not one of the KNOWN relative paths (the
# covered ones) was made by the agent. With SBX_NEW_GIT=rename (the
# security usecase) each is renamed to .git.harrbjorn-TAG (with .N when
# that is taken), so git no longer finds it; otherwise (code) a warning
# lists them. The sandbox has exited, so it cannot plant them again. A
# parent the agent made read-only gets u+w for the rename (the host user
# owns it) and its mode back afterwards. Names are agent-chosen and shown
# with sbx_visible.
sbx_new_git() {
  local dir="$1" tag="$2" rel to n parent mode new=()
  shift 2
  local -A known=()
  for rel in "$@"; do known["$rel"]=1; done
  # git can pass through a directory find cannot read (mode 0311).
  if [[ -n "$(find "$dir" -type d \( ! -readable -o ! -executable \) -print -quit 2>/dev/null)" ]]; then
    printf 'warn: git: directories below %s cannot be searched (permissions); a .git in them was not checked\n' "$(sbx_visible "$dir")" >&2
  fi
  while IFS= read -r -d '' rel; do
    [[ -n "${known["$rel"]+x}" ]] || new+=("$rel")
  done < <(sbx_git_entries "$dir")
  (( ${#new[@]} )) || return 0
  if [[ "$SBX_NEW_GIT" != rename ]]; then
    echo "warn: git: the agent created .git entries; git run there on the host (also by a shell prompt or an IDE) executes their config and hooks. Inspect or remove them first:" >&2
    for rel in "${new[@]}"; do printf '     %s\n' "$(sbx_visible "$dir/$rel")" >&2; done
    return 0
  fi
  echo ">> git: the agent created .git entries; renamed so git on the host does not run their config and hooks (inspect before renaming one back):" >&2
  for rel in "${new[@]}"; do
    to=".git.harrbjorn-$tag" n=0
    while [[ -e "$dir/${rel%.git}$to" || -L "$dir/${rel%.git}$to" ]]; do
      to=".git.harrbjorn-$tag.$((++n))"
    done
    parent="$dir/${rel%.git}" mode=""
    if [[ ! -w "$parent" ]]; then
      mode="$(stat -c %a -- "$parent")" && chmod u+w -- "$parent" 2>/dev/null || mode=""
    fi
    if mv -T -- "$dir/$rel" "$parent$to" 2>/dev/null; then
      printf '     %s -> %s\n' "$(sbx_visible "$dir/$rel")" "$to" >&2
    else
      printf 'warn: git: could not rename %s; remove it before running git there\n' "$(sbx_visible "$dir/$rel")" >&2
    fi
    if [[ -n "$mode" ]]; then chmod "$mode" -- "$parent" 2>/dev/null || true; fi
  done
}

# ---------------------------------------------- overlay (--work overlay)
# Paths whose content the host runs or loads without asking: direnv, make/
# just, npm, python build/test hooks, gradle/maven/cargo build scripts,
# version managers, pre-commit/husky, IDE and CI config, agent config. A
# review aid, not a guarantee.
SBX_OVERLAY_SENSITIVE_RE='(^|/)(\.envrc|\.env|[Mm]akefile|GNUmakefile|[Jj]ustfile|package\.json|\.npmrc|\.yarnrc(\.yml)?|setup\.py|conftest\.py|pyproject\.toml|\.pre-commit-config\.yaml|\.gitattributes|\.gitmodules|gradlew|mvnw|build\.gradle(\.kts)?|settings\.gradle(\.kts)?|pom\.xml|build\.rs|\.?mise\.toml|\.tool-versions|CLAUDE\.md|AGENTS\.md|\.gitlab-ci\.yml)$|(^|/)(\.vscode|\.idea|\.claude|\.pi|\.github|\.husky|\.devcontainer|\.cargo|\.mvn|\.direnv)/'

# sbx_visible STR — STR with control characters shown as '?': C0, DEL and
# C1 (U+0080–U+009F, which a UTF-8 terminal obeys too). Byte-wise, so the
# host's locale does not matter. For agent-chosen names on the terminal.
sbx_visible() {
  local LC_ALL=C s="$1"
  s="${s//[$'\x01'-$'\x1f'$'\x7f']/?}"
  s="${s//$'\xc2'[$'\x80'-$'\x9f']/?}"
  printf '%s' "$s"
}

# sbx_overlay_report PATCH WORKDIR — host-side summary of an overlay
# patch: diffstat, paths to review before applying (sensitive names,
# executables, symlinks) and the commands to read and apply it. Only
# parses the patch, and from / (PATCH must be absolute): run from the
# workdir, git would load its repo config, which the agent may control
# (see --work rw), and with a TTY on stdout start its pager.
sbx_overlay_report() {
  local patch="$1" wd="$2" rec line p flagged=()
  # Paths are agent-chosen: control characters (terminal escapes that could
  # hide a flagged line) are shown as '?' (sbx_visible), also in git's stat,
  # which prints them raw with core.quotePath=false.
  while IFS= read -r -d '' rec; do
    p="${rec#*$'\t'*$'\t'}"
    [[ "$p" =~ $SBX_OVERLAY_SENSITIVE_RE ]] && flagged+=("$(sbx_visible "$p")")
  done < <(git -C / apply --numstat -z "$patch")
  while IFS= read -r line; do
    if [[ "$line" =~ ^\ (create\ mode|mode\ change\ [0-7]+\ =\>)\ (100755|120000)\ (.*)$ ]]; then
      p="$(sbx_visible "${BASH_REMATCH[3]}")"
      if [[ "${BASH_REMATCH[2]}" == 100755 ]]; then flagged+=("$p (executable)")
      else flagged+=("$p (symlink)"); fi
    fi
  done < <(git -C / apply --summary "$patch")
  echo ">> overlay: the workdir was not touched; the agent's changes are a patch"
  echo "   (files ignored by .gitignore and nested repositories are not included):"
  while IFS= read -r line; do
    printf '   %s\n' "$(sbx_visible "$line")"
  done < <(git -C / apply --stat "$patch")
  if (( ${#flagged[@]} )); then
    echo "   review before applying — the host runs or follows these:"
    printf '     ! %s\n' "${flagged[@]}"
  fi
  # -+R: control characters as ^X. less -R, the default from less 712, would
  # pass the agent's escape sequences to the terminal, and they can hide lines.
  printf '   read:    less -+R %q\n' "$patch"
  printf '   apply:   git -C %q apply %q\n' "$wd" "$patch"
}

# sbx_overlay_finish RUNTIME OVL WORKDIR PATCH — after an overlay session:
# build the patch in a networkless helper (the sandbox's RUNTIME and image;
# lib/overlay-diff.sh with the untouched workdir as /lower and
# the overlay as /merged), save it as PATCH and remove the upperdir
# (whiteouts are owned by a subuid, hence podman unshare). On failure the
# upperdir is kept and its path printed, and the .git entries in it are
# dealt with (sbx_new_git): it is all the agent's.
sbx_overlay_finish() {
  local runtime="$1" ovl="$2" wd="$3" patch="$4"
  OVL_PENDING=""
  echo ">> overlay: building the patch" >&2
  if ! $PODMAN run --rm --runtime "$runtime" --network none \
        --userns=keep-id:uid=1000,gid=1000 --user 1000:1000 \
        -v "$wd:/lower:O" \
        -v "$wd:/merged:O,upperdir=$ovl/up,workdir=$ovl/wk" \
        -v "$ovl/out:/out:z" \
        --read-only --tmpfs /tmp \
        --cap-drop ALL --security-opt no-new-privileges \
        --entrypoint bash "$SBX_IMAGE" \
        -c "$(<"$SCRIPT_DIR/lib/overlay-diff.sh")" _ /lower /merged /out/changes.patch \
     || [[ ! -f "$ovl/out/changes.patch" ]]; then
    echo "error: overlay: could not build the patch; the agent's changes are kept in $ovl/up (remove with: podman unshare rm -rf $ovl)" >&2
    sbx_new_git "$ovl/up" "${ovl##*/}"
    return 1
  fi
  mv "$ovl/out/changes.patch" "$patch"
  $PODMAN unshare rm -rf "$ovl" || echo "warn: overlay: could not remove $ovl (podman unshare rm -rf $ovl)" >&2
  if [[ ! -s "$patch" ]]; then
    rm -f "$patch"
    echo ">> overlay: no changes" >&2
    return 0
  fi
  sbx_overlay_report "$patch" "$wd" >&2
}

# ------------------------------------------------ /out (--work ro, none)
# sbx_out_finish DIR — after a --work ro/none session: remove DIR (the
# session's /out) when the agent wrote nothing there, else say where it is
# and list what is in it. Names are agent-chosen: control characters
# (terminal escapes) are shown as '?' (sbx_visible). find does not follow
# links.
sbx_out_finish() {
  local dir="$1" p n=0
  if rmdir -- "$dir" 2>/dev/null; then
    echo ">> out: nothing written to /out" >&2
    return 0
  fi
  printf '>> out: the agent'"'"'s /out is kept at %q:\n' "$dir" >&2
  while IFS= read -r -d '' p; do
    if (( n++ < 20 )); then printf '     %s\n' "$(sbx_visible "$p")" >&2; fi
  done < <(find "$dir" -mindepth 1 -printf '%P\0' 2>/dev/null | sort -z)
  if (( n > 20 )); then echo "     … ($((n - 20)) more)" >&2; fi
  return 0
}
