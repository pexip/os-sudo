# autopkgtest-helper: temporary system users and groups        -*- sh -*-
#
# Creates local users and groups for the duration of a test and removes them
# again at teardown, also on failure and on signals.  Needs root, and
# passwd (useradd, chpasswd, ...) in Depends, which every Debian system has;
# loading the module checks for the programs and names the missing package.
#
# Accounts that already exist are never adopted: they could not be removed
# again without damaging the testbed.  Everything is logged to
# $FX_LOGDIR/users.log (the password is never logged).
#
# Copyright 2026 Marc Haber <mh+debian-packages@zugschlus.de>
# SPDX-License-Identifier: GPL-2.0-or-later

# Checked when the module is loaded.
fx_require useradd userdel groupadd groupdel chpasswd getent cut

# Drop nscd/sssd caches so that the change becomes visible at once.
_fx_users_flush() {
    if command -v nscd >/dev/null 2>&1; then
        nscd -i passwd 2>/dev/null || true
        nscd -i group 2>/dev/null || true
    fi
    if command -v sss_cache >/dev/null 2>&1; then
        sss_cache -E 2>/dev/null || true
    fi
    return 0
}

# Teardown helpers; fx_defer runs them in reverse order, so a user is removed
# before its group, and both after the daemons started later have stopped.
_fx_user_remove() {
    if getent passwd "$1" >/dev/null 2>&1; then
        userdel "$1" >>"$FX_LOGDIR/users.log" 2>&1 ||
            fx_log "warning: userdel $1 failed (processes left running?), see users.log"
    fi
    if [ -n "$2" ]; then rm -rf "$2"; fi
    _fx_users_flush
}

_fx_group_remove() {
    # userdel already removes a private group of the same name
    if getent group "$1" >/dev/null 2>&1; then
        groupdel "$1" >>"$FX_LOGDIR/users.log" 2>&1 ||
            fx_log "warning: groupdel $1 failed, see users.log"
    fi
    _fx_users_flush
}

# fx_group_add NAME [--gid GID] [--system]
fx_group_add() {
    fx_need_root
    fx_init
    [ $# -ge 1 ] || fx_die "usage: fx_group_add NAME [--gid GID] [--system]"
    _g_name=$1
    shift
    _g_gid=
    _g_sys=0
    while [ $# -gt 0 ]; do
        case $1 in
            --system) _g_sys=1; shift; continue ;;
            --gid) [ $# -ge 2 ] || fx_die "fx_group_add: $1 needs an argument"
                _g_gid=$2; shift 2; continue ;;
            *) fx_die "fx_group_add: unknown option $1" ;;
        esac
    done
    if getent group "$_g_name" >/dev/null 2>&1; then
        fx_die "group '$_g_name' already exists; refusing to adopt and later delete it"
    fi
    set -- groupadd
    if [ -n "$_g_gid" ]; then set -- "$@" -g "$_g_gid"; fi
    if [ "$_g_sys" -eq 1 ]; then set -- "$@" -r; fi
    "$@" "$_g_name" >>"$FX_LOGDIR/users.log" 2>&1 ||
        fx_die "groupadd $_g_name failed, see users.log"
    fx_defer _fx_group_remove "$_g_name"
    _fx_users_flush
}

# fx_user_add NAME [OPTIONS]
#   --password PW   set the clear-text password PW (default: account locked,
#                   no password login possible).  Meant for throw-away test
#                   accounts: the password is visible in your test script.
#   --uid UID       numeric user id                     (chosen by useradd)
#   --group GROUP   primary group, must exist           (new group NAME)
#   --groups G,G    supplementary groups, must exist
#   --home DIR      home directory; created, and removed again, unless it
#                   exists already                      ($FX_ROOT/home/NAME)
#   --shell SHELL                                       (/bin/sh)
#   --comment TEXT  GECOS field
#   --system        system account (no aging, uid from the system range)
fx_user_add() {
    fx_need_root
    fx_init
    [ $# -ge 1 ] || fx_die "usage: fx_user_add NAME [OPTIONS]"
    _u_name=$1
    shift
    _u_uid=
    _u_group=
    _u_groups=
    _u_home=
    _u_shell=/bin/sh
    _u_pw=
    _u_havepw=0
    _u_sys=0
    _u_comment="autopkgtest-helper test user"
    while [ $# -gt 0 ]; do
        case $1 in
            --system) _u_sys=1; shift; continue ;;
            --password|--uid|--group|--groups|--home|--shell|--comment)
                [ $# -ge 2 ] || fx_die "fx_user_add: $1 needs an argument" ;;
            *) fx_die "fx_user_add: unknown option $1" ;;
        esac
        case $1 in
            --password) _u_pw=$2; _u_havepw=1 ;;
            --uid) _u_uid=$2 ;;
            --group) _u_group=$2 ;;
            --groups) _u_groups=$2 ;;
            --home) _u_home=$2 ;;
            --shell) _u_shell=$2 ;;
            --comment) _u_comment=$2 ;;
        esac
        shift 2
    done
    if [ "$_u_havepw" -eq 1 ]; then
        # chpasswd reads "name:password" lines: an empty password would
        # create a passwordless account, a newline a second record.
        [ -n "$_u_pw" ] || fx_die "fx_user_add: empty --password is not allowed"
        case $_u_pw in
            *'
'*) fx_die "fx_user_add: --password must not contain a newline" ;;
        esac
    fi
    if getent passwd "$_u_name" >/dev/null 2>&1; then
        fx_die "user '$_u_name' already exists; refusing to adopt and later delete it"
    fi

    # primary group: a private one unless the caller names an existing one
    if [ -z "$_u_group" ]; then
        if [ "$_u_sys" -eq 1 ]; then
            fx_group_add "$_u_name" --system
        else
            fx_group_add "$_u_name"
        fi
        _u_group=$_u_name
    else
        getent group "$_u_group" >/dev/null 2>&1 ||
            fx_die "fx_user_add: group '$_u_group' does not exist"
    fi

    # home: below FX_ROOT by default, so that teardown deletes it anyway
    _u_rmhome=
    set -- useradd -g "$_u_group" -c "$_u_comment" -s "$_u_shell"
    if [ -z "$_u_home" ]; then
        _u_home=$FX_ROOT/home/$_u_name
        mkdir -p "$FX_ROOT/home"
        chmod 755 "$FX_ROOT/home"
    fi
    if [ -d "$_u_home" ]; then
        set -- "$@" -M
    else
        set -- "$@" -m
        _u_rmhome=$_u_home
    fi
    set -- "$@" -d "$_u_home"
    if [ -n "$_u_uid" ]; then set -- "$@" -u "$_u_uid"; fi
    if [ -n "$_u_groups" ]; then set -- "$@" -G "$_u_groups"; fi
    if [ "$_u_sys" -eq 1 ]; then set -- "$@" -r; fi
    "$@" "$_u_name" >>"$FX_LOGDIR/users.log" 2>&1 ||
        fx_die "useradd $_u_name failed, see users.log"
    fx_defer _fx_user_remove "$_u_name" "$_u_rmhome"

    if [ "$_u_havepw" -eq 1 ]; then
        # via stdin, so that the password never appears in a process list
        printf '%s:%s\n' "$_u_name" "$_u_pw" | chpasswd >>"$FX_LOGDIR/users.log" 2>&1 ||
            fx_die "setting the password of $_u_name failed, see users.log"
    fi
    _fx_users_flush
}

# fx_user_pw_ok NAME PASSWORD
#   True if PASSWORD is the current local password of NAME (compares against
#   the hash in the shadow database; needs root and perl).  Use it to check
#   that --password took effect, or that a program changed a password.
fx_user_pw_ok() {
    fx_require perl
    _u_hash=$(getent shadow "$1" 2>/dev/null | cut -d: -f2)
    case $_u_hash in
        ''|'!'*|'*'*) return 1 ;;   # no such user, locked or no password
    esac
    perl -e 'exit(crypt($ARGV[0], $ARGV[1]) eq $ARGV[1] ? 0 : 1)' "$2" "$_u_hash"
}
