# autopkgtest-helper: fake /dev/log                            -*- sh -*-
#
# Many testbeds (containers) have no syslog socket, and daemons such as
# sssd or sudo complain or hang without one.  Needs perl (perl-base, always
# installed) for the receiver.
#
# Every message is written to $FX_LOGDIR/syslog.log as one line, in the order
# in which it was received, so that it can be checked with fx_log_mark,
# fx_log_expect and fx_log_absent (see fixtures.sh).  Messages carry the
# syslog priority and header as sent, e.g. "<14>Nov 22 13:04:02 sudo: ...".
#
# If the testbed has a /dev/log of its own, nothing is changed and nothing is
# captured: FX_SYSLOG_CAPTURE is 0, and the log checks fail with "no log
# syslog" because the file does not exist.  A test that wants to check log
# entries can look at FX_SYSLOG_CAPTURE and skip.
#
# LEFT AS AN EXERCISE FOR A CONTRIBUTOR: fx_syslog_start --take-over, which
# also captures on a testbed that has a real /dev/log by moving it away and
# putting it back at teardown.  The pieces are there (fx_backup restores a
# symlink or socket, fx_defer runs in reverse order), but while the test runs
# the real logger gets nothing, systemd's /dev/log is a symlink into
# /run/systemd/journal, and a developer running the tests from a checkout on a
# workstation will not want that, so it must stay opt-in and refuse unless
# root and clearly told to.
#
# Copyright 2026 Marc Haber <mh+debian-packages@zugschlus.de>
# SPDX-License-Identifier: GPL-2.0-or-later

# Checked when the module is loaded.
fx_require perl

# 1 if our own /dev/log is in use and the messages are captured, else 0
FX_SYSLOG_CAPTURE=0

# fx_syslog_start    messages end up in $FX_LOGDIR/syslog.log
fx_syslog_start() {
    fx_init
    if [ -S /dev/log ]; then
        fx_log "/dev/log exists, not starting a fake syslog"
        return 0
    fi
    fx_need_root
    fx_backup /dev/log
    rm -f /dev/log
    fx_defer rm -f /dev/log
    # A datagram socket: one syslog message per datagram.  syslog(3) sends no
    # newline (and often no terminator), so one is added; reading the socket
    # with socat instead glues the messages into a single line.  The socket is
    # created with mode 0666 through the umask.
    fx_start syslog perl -MSocket -e '
        umask 0111;
        socket(S, PF_UNIX, SOCK_DGRAM, 0) or die "socket: $!";
        bind(S, sockaddr_un("/dev/log")) or die "bind /dev/log: $!";
        $| = 1;
        while (defined(recv(S, my $m, 65536, 0))) {
            $m =~ s/[\0\r\n]+\z//;
            print "$m\n";
        }'
    fx_wait_socket /dev/log 5 || fx_die "fake syslog did not create /dev/log"
    FX_SYSLOG_CAPTURE=1
}

# fx_syslog_send [-p PRIORITY] TAG MESSAGE
#   Send one message to /dev/log, framed the way syslog(3) does it: a
#   datagram "<PRIORITY>TAG: MESSAGE" without a trailing newline.  PRIORITY is
#   the number of facility*8+level, default 14 (user.info).  For tests that
#   need a message from "somebody else", or exact bytes; programs under test
#   log by themselves.  MESSAGE must be one line.  Uses perl, like the
#   receiver, so tests need no other language for this.
fx_syslog_send() {
    _fx_sp=14
    if [ "${1:-}" = "-p" ]; then
        [ $# -ge 2 ] || fx_die "fx_syslog_send: -p needs an argument"
        case $2 in
            ''|*[!0-9]*) fx_die "fx_syslog_send: priority must be a number, not '$2'" ;;
        esac
        _fx_sp=$2
        shift 2
    fi
    [ $# -eq 2 ] || fx_die "usage: fx_syslog_send [-p PRIORITY] TAG MESSAGE"
    perl -MSocket -e '
        socket(S, PF_UNIX, SOCK_DGRAM, 0) or exit 1;
        connect(S, sockaddr_un("/dev/log")) or exit 1;
        send(S, "<$ARGV[0]>$ARGV[1]: $ARGV[2]", 0) or exit 1;' \
        "$_fx_sp" "$1" "$2" || fx_die "cannot send to /dev/log"
}

# fx_log_barrier_syslog SECS   used by fx_log_absent.  The messages arrive in
# the order they were sent, so once a marker sent now is in the log, every
# message an earlier action produced is in it as well.
fx_log_barrier_syslog() {
    FX_BARRIER_N=$((${FX_BARRIER_N:-0} + 1))
    _fx_bm="fx-barrier-$$-$FX_BARRIER_N"
    # not fx_syslog_send: a send that fails here means "not caught up"
    perl -MSocket -e '
        socket(S, PF_UNIX, SOCK_DGRAM, 0) or exit 1;
        connect(S, sockaddr_un("/dev/log")) or exit 1;
        send(S, "<14>fx-barrier: $ARGV[0]", 0) or exit 1;' "$_fx_bm" ||
        return 1
    fx_wait_cmd "$1" grep -q -F -e "$_fx_bm" "$FX_LOGDIR/syslog.log"
}
