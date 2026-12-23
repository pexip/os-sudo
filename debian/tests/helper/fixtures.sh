# autopkgtest-helper core library                          -*- sh -*-
#
# Source this file from a POSIX sh (dash) test script:
#
#     . /usr/share/autopkgtest-helper/fixtures.sh
#     fx_init
#     fx_load ldap
#     ...
#
# Copyright 2026 Marc Haber <mh+debian-packages@zugschlus.de>
# SPDX-License-Identifier: GPL-2.0-or-later
#
# Sourcing this file checks that the programs the core needs are installed;
# fx_load does the same for the programs of each module, so a stanza with too
# few Depends: fails at the top of the test with the package to add.
#
# Rules of the road:
#  * Call functions from the main shell, never inside $( ). Daemons are
#    children of the calling shell and are tracked by files below FX_ROOT.
#  * The library installs an EXIT trap.  If you need your own, call
#    fx_teardown from it, or use fx_defer to register cleanup commands.
#  * All state lives in FX_ROOT; nothing outside it is changed unless you
#    ask for it (fx_install), and such changes are reverted at teardown.

FX_API_VERSION=1
: "${FX_LIBDIR:=/usr/share/autopkgtest-helper}"
# Source this file once per test script.  State is deliberately not
# exported, so scripts started by a test begin with a clean slate.
FX_ROOT=

# ---------------------------------------------------------------- messages

fx_log() { printf 'fixtures: %s\n' "$*"; }

fx_die() {
    printf 'fixtures: ERROR: %s\n' "$*" >&2
    exit 1
}

# Tell autopkgtest the test cannot run here (needs "Restrictions: skippable").
fx_skip() {
    printf 'fixtures: SKIP: %s\n' "$*" >&2
    exit 77
}

fx_step() { printf '========= %s\n' "$*"; }

# ------------------------------------------------------------ dependencies
#
# Test stanzas in debian/tests/control may declare minimal Depends:, so the
# library verifies that the programs it needs are really installed and says
# which package to add if they are not.

# _fx_pkg_for COMMAND   print the package that provides COMMAND.
# To make the library know another program whose package is not named like
# the program, add a line to the case below.  Anything not listed is assumed
# to come from a package of the same name (openssl, socat, python3, ...).
_fx_pkg_for() {
    case $1 in
        ps|pgrep|pkill|pwdx|free|uptime|vmstat|watch|top|sysctl) echo procps ;;
        slapd|slapadd|slapcat|slapindex|slaptest) echo slapd ;;
        ldap*) echo ldap-utils ;;
        useradd|userdel|usermod|groupadd|groupdel|groupmod|chpasswd|chage) echo passwd ;;
        *) echo "$1" ;;
    esac
}

# fx_require PROG[:PACKAGE]...
#   Abort unless every PROG is found in $PATH.  All missing programs are
#   reported at once, together with the Depends: line to put into this
#   test's stanza in debian/tests/control.  The package is looked up in
#   _fx_pkg_for; write PROG:PACKAGE for a one-off mapping.
#   Call it from a module file (checked when the module is loaded), or at
#   the top of a function that needs the program (checked when it is used).
fx_require() {
    _fx_miss=
    _fx_pkgs=
    for _fx_c; do
        case $_fx_c in
            *:*) _fx_p=${_fx_c#*:}; _fx_c=${_fx_c%%:*} ;;
            *) _fx_p=$(_fx_pkg_for "$_fx_c") ;;
        esac
        if command -v "$_fx_c" >/dev/null 2>&1; then continue; fi
        _fx_miss="$_fx_miss
    $_fx_c (package: $_fx_p)"
        case " $_fx_pkgs " in
            *" $_fx_p "*) ;;
            *) _fx_pkgs="$_fx_pkgs $_fx_p" ;;
        esac
    done
    [ -z "$_fx_miss" ] || {
        _fx_dep=
        for _fx_p in $_fx_pkgs; do
            _fx_dep="$_fx_dep${_fx_dep:+, }$_fx_p"
        done
        fx_die "required program(s) not found:$_fx_miss
    Add the package(s) to the Depends: field of this test's stanza in
    debian/tests/control, e.g.:
        Depends: $_fx_dep, @"
    }
}

fx_need_root() {
    [ "$(id -u)" -eq 0 ] ||
        fx_die "this test needs root; add 'Restrictions: needs-root' to debian/tests/control"
}

# ------------------------------------------------------------------ quoting

fx_quote() {
    printf "'"
    printf '%s' "$1" | sed "s/'/'\\\\''/g"
    printf "'"
}

# fx_subst SRC DEST VAR...   replace @VAR@ in SRC by the value of $VAR
fx_subst() {
    _fx_src=$1
    _fx_dst=$2
    shift 2
    _fx_scr=
    for _fx_v; do
        eval "_fx_val=\${$_fx_v}"
        _fx_val=$(printf '%s' "$_fx_val" | sed 's/[\\&|]/\\&/g')
        _fx_scr="$_fx_scr;s|@$_fx_v@|$_fx_val|g"
    done
    sed -e "${_fx_scr#;}" "$_fx_src" >"$_fx_dst"
}

# -------------------------------------------------------- init and teardown

fx_init() {
    [ -z "$FX_ROOT" ] || return 0
    FX_ROOT=$(mktemp -d "${FX_TMPBASE:-${TMPDIR:-/tmp}}/fx.XXXXXXXX") ||
        fx_die "cannot create temporary directory"
    # daemons running as other users must be able to traverse FX_ROOT
    chmod 755 "$FX_ROOT"
    FX_LOGDIR=$FX_ROOT/log
    FX_RUNDIR=$FX_ROOT/run
    FX_BACKUPDIR=$FX_ROOT/backup
    mkdir "$FX_LOGDIR" "$FX_RUNDIR" "$FX_BACKUPDIR"
    : >"$FX_ROOT/cleanup.sh"
    FX_BACKUP_N=0
    trap _fx_exit_handler EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
}

# Register a command to run at teardown (last registered runs first).
fx_defer() {
    _fx_line=
    for _fx_a; do
        _fx_line="$_fx_line $(fx_quote "$_fx_a")"
    done
    printf '%s\n' "${_fx_line# }" >>"$FX_ROOT/cleanup.sh"
}

_fx_exit_handler() {
    _fx_rc=$?
    trap - EXIT
    fx_teardown "$_fx_rc"
    exit "$_fx_rc"
}

# fx_teardown [EXIT_STATUS]
fx_teardown() {
    _fx_status=${1:-0}
    [ -n "$FX_ROOT" ] || return 0
    set +e
    if [ -s "$FX_ROOT/cleanup.sh" ]; then
        tac "$FX_ROOT/cleanup.sh" >"$FX_ROOT/cleanup.rev"
        # shellcheck disable=SC1090
        . "$FX_ROOT/cleanup.rev"
    fi
    if [ "$_fx_status" -ne 0 ] || [ -n "${FX_KEEP_LOGS:-}" ]; then
        for _fx_l in "$FX_LOGDIR"/*; do
            [ -f "$_fx_l" ] || continue
            if [ "$_fx_status" -ne 0 ]; then
                printf '\n==== %s (last 40 lines) ====\n' "${_fx_l##*/}" >&2
                tail -n 40 "$_fx_l" >&2
            fi
        done
        if [ -n "${AUTOPKGTEST_ARTIFACTS:-}" ] && [ -d "$AUTOPKGTEST_ARTIFACTS" ]; then
            mkdir -p "$AUTOPKGTEST_ARTIFACTS/fixtures"
            cp -a "$FX_LOGDIR"/. "$AUTOPKGTEST_ARTIFACTS/fixtures/" 2>/dev/null
        fi
    fi
    rm -rf "$FX_ROOT"
    FX_ROOT=
}

# ----------------------------------------------- system files, with revert

# _fx_restore SAVED ORIGINAL: put the saved copy back, replacing what is there
_fx_restore() {
    rm -rf "$2"
    cp -a "$1" "$2"
}

# _fx_rmdir_quiet DIR: remove DIR if it is empty, silently otherwise
_fx_rmdir_quiet() { rmdir "$1" 2>/dev/null || true; }

# _fx_mkparents DIR: like mkdir -p, but directories that did not exist are
# removed again at teardown (if still empty), parents last.
_fx_mkparents() {
    if [ -d "$1" ]; then return 0; fi
    _fx_mkparents "$(dirname "$1")"
    mkdir "$1" || fx_die "cannot create directory $1"
    fx_defer _fx_rmdir_quiet "$1"
}

# fx_backup PATH: remember PATH (a file, symlink or whole directory) and
# restore it, or remove it if it did not exist, at teardown
fx_backup() {
    FX_BACKUP_N=$((FX_BACKUP_N + 1))
    if [ -e "$1" ] || [ -L "$1" ]; then
        cp -a "$1" "$FX_BACKUPDIR/$FX_BACKUP_N"
        fx_defer _fx_restore "$FX_BACKUPDIR/$FX_BACKUP_N" "$1"
    else
        fx_defer rm -rf "$1"
    fi
}

# fx_install SRC DEST [MODE [OWNER[:GROUP]]]
#   Missing parent directories are created and removed again at teardown.
fx_install() {
    _fx_mkparents "$(dirname "$2")"
    fx_backup "$2"
    cp "$1" "$2"
    if [ -n "${3:-}" ]; then chmod "$3" "$2"; fi
    if [ -n "${4:-}" ]; then chown "$4" "$2"; fi
}

# fx_edit [--allow-noop] FILE SED-SCRIPT
#   Edit FILE in place with sed; the original is restored at teardown.
#   Symlinks are followed (the real file is saved).  A script that changes
#   nothing is an error unless --allow-noop is given: a silently ineffective
#   edit would otherwise let the test run against the wrong configuration.
fx_edit() {
    _fx_eok=0
    if [ "${1:-}" = "--allow-noop" ]; then
        _fx_eok=1
        shift
    fi
    [ $# -eq 2 ] || fx_die "usage: fx_edit [--allow-noop] FILE SED-SCRIPT"
    _fx_ef=$(readlink -f "$1") || fx_die "fx_edit: cannot resolve $1"
    [ -f "$_fx_ef" ] || fx_die "fx_edit: $1 is not a regular file"
    fx_backup "$_fx_ef"
    sed -i -e "$2" "$_fx_ef" || fx_die "fx_edit: sed failed on $1"
    if [ "$_fx_eok" -eq 0 ] && cmp -s "$_fx_ef" "$FX_BACKUPDIR/$FX_BACKUP_N"; then
        fx_die "fx_edit: script did not change $1 (use --allow-noop if that is fine)"
    fi
}

# fx_mkdir DIR [OWNER[:GROUP]]   create DIR (mode 750) below FX_ROOT
fx_mkdir() {
    mkdir -p "$1"
    chmod 750 "$1"
    if [ -n "${2:-}" ]; then chown "$2" "$1"; fi
}

# --------------------------------------------------------------- processes

# fx_alive PID: true if PID exists and is not a zombie
fx_alive() {
    [ -n "$1" ] && [ -r "/proc/$1/status" ] || return 1
    ! grep -q '^State:[[:space:]]*[ZX]' "/proc/$1/status" 2>/dev/null
}

fx_alive_name() {
    fx_alive "$(cat "$FX_RUNDIR/$1.pid" 2>/dev/null)"
}

# fx_start NAME CMD [ARGS...]
#   Run CMD in the background; it must stay in the foreground itself.
#   Output goes to $FX_LOGDIR/NAME.log.  Stopped automatically at teardown.
fx_start() {
    _fx_name=$1
    shift
    [ ! -f "$FX_RUNDIR/$_fx_name.pid" ] || fx_die "daemon '$_fx_name' already started"
    "$@" >"$FX_LOGDIR/$_fx_name.log" 2>&1 </dev/null &
    echo "$!" >"$FX_RUNDIR/$_fx_name.pid"
    fx_defer fx_stop "$_fx_name"
}

# fx_adopt NAME PIDFILE   track a daemon that forked itself into the background
fx_adopt() {
    _fx_i=0
    while [ ! -s "$2" ] && [ "$_fx_i" -lt 100 ]; do
        sleep 0.1
        _fx_i=$((_fx_i + 1))
    done
    [ -s "$2" ] || fx_die "pidfile $2 did not appear"
    cp "$2" "$FX_RUNDIR/$1.pid"
    fx_defer fx_stop "$1"
}

fx_stop() {
    _fx_f=$FX_RUNDIR/$1.pid
    [ -f "$_fx_f" ] || return 0
    _fx_pid=$(cat "$_fx_f")
    if fx_alive "$_fx_pid"; then
        kill -TERM "$_fx_pid" 2>/dev/null || true
        _fx_i=0
        while fx_alive "$_fx_pid" && [ "$_fx_i" -lt 50 ]; do
            sleep 0.1
            _fx_i=$((_fx_i + 1))
        done
        if fx_alive "$_fx_pid"; then
            fx_log "$1 ignored SIGTERM, sending SIGKILL"
            kill -KILL "$_fx_pid" 2>/dev/null || true
            sleep 0.2
        fi
    fi
    wait "$_fx_pid" 2>/dev/null || true
    rm -f "$_fx_f"
}

# ----------------------------------------------------------------- waiting

# fx_wait_cmd TIMEOUT CMD...   retry CMD every 0.2 s until it succeeds
fx_wait_cmd() {
    _fx_n=$(($1 * 5))
    shift
    while ! "$@"; do
        _fx_n=$((_fx_n - 1))
        [ "$_fx_n" -gt 0 ] || return 1
        sleep 0.2
    done
}

# fx_is_listening PORT: some local TCP socket listens on PORT
fx_is_listening() {
    _fx_hex=$(printf '%04X' "$1")
    for _fx_t in /proc/net/tcp /proc/net/tcp6; do
        [ -r "$_fx_t" ] || continue
        if awk -v p="$_fx_hex" '
                $4 == "0A" { n = split($2, a, ":"); if (a[n] == p) f = 1 }
                END { exit !f }' "$_fx_t"; then
            return 0
        fi
    done
    return 1
}

fx_wait_listen() { fx_wait_cmd "${2:-10}" fx_is_listening "$1"; }

_fx_is_socket() { [ -S "$1" ]; }
fx_wait_socket() { fx_wait_cmd "${2:-10}" _fx_is_socket "$1"; }

# fx_free_port: print an unused TCP port (below the ephemeral range).
# Inherently racy; prefer unix sockets where the daemon supports them.
fx_free_port() {
    while :; do
        _fx_p=$(($(od -An -N2 -tu2 /dev/urandom) % 10000 + 20000))
        fx_is_listening "$_fx_p" || break
    done
    printf '%s\n' "$_fx_p"
}

# --------------------------------------------------------------- log entries
#
# Check that an action of the test wrote (or did not write) a log entry.
# NAME is a log file below $FX_LOGDIR without the ".log": the output of a
# daemon started with fx_start NAME, or syslog (see the syslog module).
#
#   fx_log_mark NAME
#       Remember the current end of the log.  Later checks look only at what
#       was logged after the mark; without a mark they look at the whole file.
#       A new fx_log_mark replaces the old one.
#   fx_log_expect [-E] [-n N] [-t SECS] NAME PATTERN
#       Wait up to SECS (default 5) until PATTERN has appeared on at least N
#       (default 1) lines after the mark.  Logs are written asynchronously,
#       so a plain grep right after the action is racy.  PATTERN is a fixed
#       string, or a regular expression with -E.  On failure the entries that
#       did arrive are shown and the test fails.
#   fx_log_absent [-E] [-t SECS] NAME PATTERN
#       Fail if PATTERN appears after the mark.  Absence can only be shown
#       after the logger has caught up: the log may provide a barrier
#       (fx_log_barrier_NAME, as the syslog module does); other logs get a
#       grace period of SECS (default 1) seconds.

# _fx_log_opts ARG...: parse leading options, set _fx_gm _fx_need _fx_tmo
# (_fx_tset: -t given) and _fx_nargs (number of arguments used)
_fx_log_opts() {
    _fx_gm=-F
    _fx_need=1
    _fx_nset=0
    _fx_tmo=5
    _fx_tset=0
    _fx_nargs=0
    while [ $# -gt 0 ]; do
        case $1 in
            -E) _fx_gm=-E; shift; _fx_nargs=$((_fx_nargs + 1)); continue ;;
            -n|-t)
                [ $# -ge 2 ] || fx_die "$1 needs an argument"
                case $2 in
                    ''|*[!0-9]*) fx_die "$1 needs a number, not '$2'" ;;
                esac
                if [ "$1" = -n ]; then
                    [ "$2" -ge 1 ] || fx_die "-n needs a positive number"
                    _fx_need=$2
                    _fx_nset=1
                else
                    _fx_tmo=$2
                    _fx_tset=1
                fi
                shift 2
                _fx_nargs=$((_fx_nargs + 2))
                continue ;;
            -*) fx_die "unknown option $1" ;;
        esac
        break
    done
}

# _fx_log_setup NAME PATTERN: find the log and the mark
_fx_log_setup() {
    case $1 in
        ''|*/*|.*) fx_die "invalid log name '$1'" ;;
    esac
    _fx_lp=$FX_LOGDIR/$1.log
    [ -f "$_fx_lp" ] ||
        fx_die "no log '$1' ($_fx_lp): start the daemon with fx_start $1, or load a module that provides it"
    _fx_pat=$2
    _fx_off=0
    if [ -f "$FX_RUNDIR/mark.$1" ]; then _fx_off=$(cat "$FX_RUNDIR/mark.$1"); fi
}

# the log entries after the mark
_fx_log_new() { tail -c +$((_fx_off + 1)) "$_fx_lp"; }

_fx_log_enough() {
    _fx_cnt=$(_fx_log_new | grep -c "$_fx_gm" -e "$_fx_pat" || true)
    [ "$_fx_cnt" -ge "$_fx_need" ]
}

# _fx_log_show: print the entries after the mark (the last 20 lines)
_fx_log_show() {
    if [ -n "$(_fx_log_new | head -n 1)" ]; then
        _fx_log_new | tail -n 20 | sed 's/^/    | /' >&2
    else
        echo "    (nothing logged after the mark)" >&2
    fi
}

fx_log_mark() {
    _fx_log_setup "$1" ""
    _fx_sz=$(wc -c <"$_fx_lp")
    echo "$((_fx_sz))" >"$FX_RUNDIR/mark.$1"
}

fx_log_expect() {
    _fx_log_opts "$@"
    shift "$_fx_nargs"
    [ $# -eq 2 ] || fx_die "usage: fx_log_expect [-E] [-n N] [-t SECS] NAME PATTERN"
    _fx_log_setup "$1" "$2"
    _fx_ln=$1
    if ! fx_wait_cmd "$_fx_tmo" _fx_log_enough; then
        _fx_log_enough || true
        printf >&2 'log %s: "%s" found on %s line(s) after %s s, expected at least %s; entries after the mark:\n' \
            "$_fx_ln" "$_fx_pat" "${_fx_cnt:-0}" "$_fx_tmo" "$_fx_need"
        _fx_log_show
        fx_fail "expected log entry missing in $_fx_ln"
    fi
}

fx_log_absent() {
    _fx_log_opts "$@"
    shift "$_fx_nargs"
    [ $# -eq 2 ] || fx_die "usage: fx_log_absent [-E] [-t SECS] NAME PATTERN"
    [ "$_fx_nset" -eq 0 ] || fx_die "-n makes no sense for fx_log_absent"
    _fx_log_setup "$1" "$2"
    _fx_ln=$1
    if type "fx_log_barrier_$_fx_ln" >/dev/null 2>&1; then
        "fx_log_barrier_$_fx_ln" "$_fx_tmo" ||
            fx_die "log $_fx_ln: the logger did not catch up within $_fx_tmo s"
    elif [ "$_fx_tset" -eq 1 ]; then
        sleep "$_fx_tmo"
    else
        sleep 1
    fi
    if _fx_log_enough; then
        printf >&2 'log %s: unexpected entry "%s"; entries after the mark:\n' "$_fx_ln" "$_fx_pat"
        _fx_log_show
        fx_fail "unexpected log entry in $_fx_ln"
    fi
}

# -------------------------------------------------------------- assertions

fx_fail() {
    printf >&2 'FAIL: %s\n' "$*"
    exit 1
}

# fx_assert_contains FILE STRING...   every STRING must occur in FILE
fx_assert_contains() {
    _fx_file=$1
    shift
    for _fx_str; do
        if ! grep -q -F -e "$_fx_str" "$_fx_file"; then
            printf >&2 '"%s" missing in %s; content was:\n' "$_fx_str" "$_fx_file"
            cat >&2 "$_fx_file"
            fx_fail "unexpected content in $_fx_file"
        fi
    done
}

# ----------------------------------------------------------------- modules

fx_load() {
    [ -r "$FX_LIBDIR/modules/$1.sh" ] || fx_die "no such fixture module: $1"
    # shellcheck disable=SC1090
    . "$FX_LIBDIR/modules/$1.sh"
}

# ------------------------------------------- check at source time
#
# Programs the core library itself relies on (everything else is checked by
# the module or function that needs it, e.g. openssl in the tls module).
# Add new core requirements here.
fx_require awk
