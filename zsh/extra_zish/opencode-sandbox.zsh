#!/usr/bin/env zsh

# opencode-sandbox.zsh — External bubblewrap jail for opencode (zsh function)
#
# Same policy as claude.zsh:
#   - Network: fully open (no restrictions)
#   - Filesystem: project dir + explicit config paths only
#   - Environment: cleared; only an explicit allowlist is passed in
#   - Data/state/cache are isolated per project and the server is private
#   - Everything else: invisible or read-only
#
# Usage:
#   opencode-sandbox                                          # current dir
#   opencode-sandbox /path/to/project                         # specific project
#   opencode-sandbox /path/to/project run "do thing"          # pass args to opencode

opencode-sandbox() {
    # Local option scope: nothing here leaks into your interactive shell.
    emulate -L zsh
    setopt err_return pipe_fail

    # NOTE: never use `path` as a variable name in zsh — it's tied to $PATH.
    local p project_dir oc_bin kube_src ssh_cfg_src
    local gh_state=none kube_state=none

    # ── Configuration ──────────────────────────────────────────────
    if [[ -n ${1:-} && -d $1 ]]; then
        project_dir=${1:A}   # absolute, symlinks resolved (like realpath)
        shift
    else
        project_dir=$PWD
    fi

    # Stable per-project key for isolated opencode data, state, and cache.
    local project_key=$(print -rn -- "$project_dir" | sha256sum | cut -c1-16)
    local sandbox_root=$HOME/.local/share/opencode-sandbox/$project_key
    local sandbox_data=$sandbox_root/data
    local sandbox_state=$sandbox_root/state
    local sandbox_cache=$sandbox_root/cache

    # Paths opencode gets read-write access to (project and shared config)
    local -a rw_paths=(
        $project_dir
        $HOME/.config/opencode
    )

    # Per-project source/target pairs mounted over the default opencode dirs.
    local -a rw_bind_src=(
        $sandbox_data
        $sandbox_state
        $sandbox_cache
    )
    local -a rw_bind_dst=(
        $HOME/.local/share/opencode
        $HOME/.local/state/opencode
        $HOME/.cache/opencode
    )

    # Paths opencode gets read-only access to
    local -a ro_paths=(
        /usr /lib /lib64 /etc /bin /sbin /opt /nix/store
        /nix/var/nix/profiles /nix/var/nix/daemon-socket
        $HOME/.nix-profile/bin
        $HOME/.opencode/bin
        $HOME/.config/gh
        $HOME/.gitconfig
        $HOME/.ssh/id_ed25519_only_git
        $HOME/.ssh/id_ed25519_only_git.pub
        $HOME/.ssh/claude
        $HOME/.ssh/claude.pub
        $HOME/.ssh/known_hosts
        $HOME/.secrets/llama-server-api-key
    )

    # Paths explicitly denied (masked with an empty tmpfs)
    local -a deny_paths=(
        $HOME/.gnupg/private-keys-v1.d
    )

    # ── Preflight checks ──────────────────────────────────────────
    if (( ! $+commands[bwrap] )); then
        print -u2 "ERROR: bubblewrap not installed."
        print -u2 "  Arch BTW: paru -S bubblewrap"
        return 1
    fi

    # The function shadows the command name, so look up the binary directly.
    if (( ! $+commands[opencode] )); then
        print -u2 "ERROR: opencode not found in PATH."
        print -u2 "  Arch BTW: paru -S opencode-bin"
        return 1
    fi

    # Resolve opencode binary through symlinks (like readlink -f)
    oc_bin=${commands[opencode]:A}

    # The binary must be visible inside the jail. Add its directory
    # read-only if no other ro path covers it already.
    local covered=0
    for p in $ro_paths; do
        [[ $oc_bin == $p/* ]] && covered=1 && break
    done
    (( covered )) || ro_paths+=(${oc_bin:h})

    # State dirs must exist on the host. Otherwise the bind is skipped and
    # opencode writes into the throwaway tmpfs home.
    for p in ${rw_paths[2,-1]} $sandbox_data $sandbox_state $sandbox_cache; do
        [[ -e $p ]] || mkdir -p -- $p
    done

    # Seed each new project cache with the shared PTY helper if present.
    if [[ ! -e $sandbox_cache/bin && -d $HOME/.cache/opencode ]]; then
        cp -a -- $HOME/.cache/opencode/. $sandbox_cache/ 2>/dev/null || true
    fi

    # ── Secrets ───────────────────────────────────────────────────
    # These are fed to bwrap over a file descriptor (--args), NOT on the
    # command line, so they never show up in /proc/<pid>/cmdline.
    local -a secret_args

    local gh_token_file=$HOME/.config/gh-sandbox-token
    if [[ -f $gh_token_file && -r $gh_token_file ]]; then
        local gh_token=$(<$gh_token_file)   # trailing newline stripped
        if [[ -n $gh_token ]]; then
            secret_args+=(--setenv GH_TOKEN $gh_token)
            gh_state="~/.config/gh-sandbox-token"
        fi
    fi

    # ── Kubeconfig ────────────────────────────────────────────────
    # Mounted at the default location so kubectl finds it without KUBECONFIG.
    if [[ -f $HOME/.kube/claude-sandbox-config ]]; then
        kube_src=$HOME/.kube/claude-sandbox-config
        kube_state="${kube_src/#$HOME/~} (ro)"
    elif [[ -f $HOME/.kube/config ]]; then
        kube_src=$HOME/.kube/config
        kube_state="${kube_src/#$HOME/~} (ro, OIDC fallback)"
        print -u2 "Warning: no ~/.kube/claude-sandbox-config found — falling back to the OIDC-based kubeconfig, which cannot authenticate headlessly in the sandbox."
    fi

    # ── SSH config ────────────────────────────────────────────────
    # The host file is owned by a uid that the user namespace does not map,
    # so ssh rejects it ("Bad owner or permissions"). Feed a copy in over
    # fd 4 instead; bwrap creates it owned by the sandbox user.
    [[ -r $HOME/.ssh/config ]] && ssh_cfg_src=$HOME/.ssh/config

    # ── Build bwrap arguments ─────────────────────────────────────
    local -a args

    # Wipe the inherited host environment. Must come first: bwrap applies
    # --clearenv/--setenv in order, so every --setenv below survives it.
    args+=(--clearenv)

    # Process isolation
    args+=(--unshare-pid --die-with-parent)

    # Network intentionally NOT unshared. To lock it down:
    # args+=(--unshare-net)

    # Essential virtual filesystems
    args+=(--proc /proc)
    args+=(--dev /dev)
    args+=(--tmpfs /run)

    # Read-only system mounts (non-home)
    for p in $ro_paths; do
        [[ -e $p && $p != $HOME(|/*) ]] && args+=(--ro-bind $p $p)
    done

    # Private /tmp
    args+=(--tmpfs /tmp)

    # Read-write mounts (non-home)
    for p in $rw_paths; do
        [[ -e $p && $p != $HOME(|/*) ]] && args+=(--bind $p $p)
    done

    # Empty tmpfs $HOME — MUST precede all home-relative binds
    args+=(--tmpfs $HOME)

    # Read-only home-relative paths on top of tmpfs home
    for p in $ro_paths; do
        [[ -e $p && $p == $HOME/* ]] && args+=(--ro-bind $p $p)
    done

    # Read-write home-relative paths on top of tmpfs home
    for p in $rw_paths; do
        [[ -e $p && $p == $HOME/* ]] && args+=(--bind $p $p)
    done

    # Per-project opencode data, state, and cache on top of tmpfs home
    local -i i
    for (( i = 1; i <= $#rw_bind_src; i++ )); do
        args+=(--bind $rw_bind_src[i] $rw_bind_dst[i])
    done

    # SSH config copy (after the tmpfs home, or it would be wiped)
    [[ -n $ssh_cfg_src ]] && args+=(--perms 0600 --ro-bind-data 4 $HOME/.ssh/config)

    # ssh checks the owner of every Include'd file, so the "nobody"-owned
    # /etc/ssh/ssh_config.d/*.conf are fatal too. Hide them.
    [[ -d /etc/ssh/ssh_config.d ]] && args+=(--tmpfs /etc/ssh/ssh_config.d)

    # Kubeconfig (after the tmpfs home, or it would be wiped)
    [[ -n $kube_src ]] && args+=(--ro-bind $kube_src $HOME/.kube/config)

    # Bind project dir again last (covers the case where it's $HOME-relative
    # and got shadowed, or lives outside $HOME)
    args+=(--bind $project_dir $project_dir)

    # Mask sensitive paths on top of everything
    for p in $deny_paths; do
        [[ -e $p ]] && args+=(--tmpfs $p)
    done

    args+=(--chdir $project_dir)

    # ── Environment allowlist ─────────────────────────────────────
    args+=(--setenv HOME    $HOME)
    args+=(--setenv USER    ${USER:-$(whoami)})
    args+=(--setenv LOGNAME ${USER:-$(whoami)})
    args+=(--setenv PATH    /usr/local/bin:/usr/bin:$HOME/.nix-profile/bin:/nix/var/nix/profiles/default/bin)
    args+=(--setenv TERM    ${TERM:-xterm-256color})
    args+=(--setenv LANG    ${LANG:-en_US.UTF-8})
    args+=(--setenv SHELL   /bin/bash)
    # Nix sees itself as root in the user namespace and picks the read-only
    # local store unless told to go through the daemon.
    args+=(--setenv NIX_REMOTE daemon)
    # The binary is read-only in the jail; the updater can only fail.
    args+=(--setenv OPENCODE_DISABLE_AUTOUPDATE 1)
    [[ -n ${COLORTERM:-} ]] && args+=(--setenv COLORTERM $COLORTERM)

    # ── Summary ────────────────────────────────────────────────────
    # Rows are label/value/colour triples; an empty label draws a divider.
    local -a rows=(
        Project "${project_dir/#$HOME/~}"          bold
        ''      ''                                 ''
        Network     "open (no restrictions)"           yellow
        Env         "cleared (allowlist only)"         ''
        /tmp        "private tmpfs"                    ''
        Write       "project, config, per-project state" ''
        Read        "system, gh, git, ssh (git key)"   ''
        GitHub      $gh_state                          ''
        Kube        $kube_state                        ''
    )
    local title=" opencode · bubblewrap sandbox " k v col
    local -i width=54 vw=width-11   # inner width; value column width

    # Colour only when stdout is a terminal.
    local dim= rst= bold= yellow=
    [[ -t 1 ]] && dim=$'\e[2m' rst=$'\e[0m' bold=$'\e[1m' yellow=$'\e[33m'

    print -r -- "$dim╭─$rst$bold$title$rst$dim${(pl:width-1-${#title}::─:)}╮$rst"
    for k v col in "${rows[@]}"; do
        if [[ -z $k ]]; then
            print -r -- "$dim├${(pl:width::─:)}┤$rst"
            continue
        fi
        (( ${#v} > vw )) && v="…${v[-(vw-1),-1]}"
        print -r -- "$dim│$rst ${(r:10:)k} ${(P)col}${(r:vw:)v}$rst $dim│$rst"
    done
    print -r -- "$dim╰${(pl:width::─:)}╯$rst"
    print

    # ── Launch ─────────────────────────────────────────────────────
    # No `exec` here: in a function, exec would replace your interactive shell.
    if (( $#secret_args )); then
        # --args 3 reads NUL-separated extra args from fd 3. It comes after
        # --clearenv (inside $args), so the secret --setenv isn't wiped.
        bwrap $args --args 3 $oc_bin --standalone "$@" \
            3< <(print -rN -- $secret_args) 4< ${ssh_cfg_src:-/dev/null}
    else
        bwrap $args $oc_bin --standalone "$@" 4< ${ssh_cfg_src:-/dev/null}
    fi
}
