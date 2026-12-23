# autopkgtest-helper: private OpenLDAP (slapd) instance        -*- sh -*-
#
# Needs in Depends: slapd, ldap-utils (and openssl for --tls).
# Never touches the system slapd instance, /etc/ldap or /var/lib/ldap.
#
# Copyright 2026 Marc Haber <mh+debian-packages@zugschlus.de>
# SPDX-License-Identifier: GPL-2.0-or-later

# Checked when the module is loaded.
fx_require slapd slapadd ldapwhoami ldapadd ldapmodify ldapsearch

_fx_ldap_urlenc() { printf '%s' "$1" | sed 's,/,%2F,g'; }

_fx_ldap_ready() {
    fx_alive_name slapd ||
        fx_die "slapd exited during startup. If AppArmor is active, its slapd profile may deny access to $FX_ROOT (try aa-complain /usr/sbin/slapd)"
    ldapwhoami -x -H "$LDAP_IPC_URI" >/dev/null 2>&1
}

# fx_ldap_start [OPTIONS]
#   --suffix DN        database suffix                (dc=example,dc=org)
#   --admin-pw PW      password of cn=admin,SUFFIX    (secret)
#   --ldif FILE        load FILE offline with slapadd; repeatable, in order
#   --schema NAME|FILE extra schema, NAME = /etc/ldap/schema/NAME.schema;
#                      core cosine nis inetorgperson are always loaded
#   --tls              also generate a CA+certificate and use ldaps://
#   --port PORT        TCP port                       (random free port)
#   --listen HOST      listen address                 (localhost)
#   --conf-snippet F   append F to the database section of slapd.conf
#   --no-base          do not generate the suffix entry (supply it in an --ldif)
#
# Exports: LDAP_URI LDAP_IPC_URI LDAP_BASE LDAP_BINDDN LDAP_BINDPW LDAP_PORT
#          LDAP_CACERT (with --tls) LDAPCONF LDAPTLS_CACERT (with --tls)
fx_ldap_start() {
    fx_init
    _l_suffix=dc=example,dc=org
    _l_pw=secret
    _l_schemas="core cosine nis inetorgperson"
    _l_ldifs=
    _l_tls=0
    _l_port=
    _l_listen=localhost
    _l_base=1
    _l_extra=
    while [ $# -gt 0 ]; do
        case $1 in
            --tls) _l_tls=1; shift; continue ;;
            --no-base) _l_base=0; shift; continue ;;
            --suffix|--admin-pw|--schema|--ldif|--port|--listen|--conf-snippet)
                [ $# -ge 2 ] || fx_die "fx_ldap_start: $1 needs an argument" ;;
            *) fx_die "fx_ldap_start: unknown option $1" ;;
        esac
        case $1 in
            --suffix) _l_suffix=$2 ;;
            --admin-pw) _l_pw=$2 ;;
            --schema) _l_schemas="$_l_schemas $2" ;;
            --ldif) _l_ldifs="$_l_ldifs
$2" ;;
            --port) _l_port=$2 ;;
            --listen) _l_listen=$2 ;;
            --conf-snippet) _l_extra=$2 ;;
        esac
        shift 2
    done

    _l_dir=$FX_ROOT/ldap
    _l_conf=$_l_dir/slapd.conf
    _l_user=
    if [ "$(id -u)" -eq 0 ]; then
        getent passwd openldap >/dev/null ||
            fx_die "user 'openldap' does not exist (is slapd installed?)"
        _l_user=openldap
    fi
    mkdir -p "$_l_dir/data"
    if [ -z "$_l_port" ]; then _l_port=$(fx_free_port); fi

    _l_scheme=ldap
    if [ "$_l_tls" -eq 1 ]; then
        _l_scheme=ldaps
        fx_load tls
        fx_cert slapd
        cp "$FX_CERTDIR/slapd.crt" "$FX_CERTDIR/slapd.key" "$_l_dir/"
    fi

    # --- slapd.conf
    {
        for _l_s in $_l_schemas; do
            case $_l_s in
                */*) _l_f=$_l_s ;;
                *) _l_f=/etc/ldap/schema/$_l_s.schema ;;
            esac
            [ -r "$_l_f" ] || fx_die "LDAP schema not found: $_l_f"
            echo "include $_l_f"
        done
        echo "pidfile $_l_dir/slapd.pid"
        echo "argsfile $_l_dir/slapd.args"
        for _l_m in /usr/lib/ldap /usr/lib/*/ldap /usr/lib64/ldap; do
            if [ -e "$_l_m/back_mdb.so" ]; then
                echo "modulepath $_l_m"
                echo "moduleload back_mdb"
                break
            fi
        done
        if [ "$_l_tls" -eq 1 ]; then
            echo "TLSCACertificateFile $FX_CA_CERT"
            echo "TLSCertificateFile $_l_dir/slapd.crt"
            echo "TLSCertificateKeyFile $_l_dir/slapd.key"
        fi
        echo "database mdb"
        echo "maxsize 104857600"
        echo "suffix \"$_l_suffix\""
        echo "rootdn \"cn=admin,$_l_suffix\""
        echo "rootpw \"$_l_pw\""
        echo "directory $_l_dir/data"
        echo "index objectClass eq"
        if [ -n "$_l_extra" ]; then cat "$_l_extra"; fi
    } >"$_l_conf"
    cp "$_l_conf" "$FX_LOGDIR/slapd.conf"

    # --- offline load
    if [ "$_l_base" -eq 1 ]; then
        _l_rdn=${_l_suffix%%,*}
        case $_l_rdn in
            dc=*) ;;
            *) fx_die "cannot generate a base entry for $_l_suffix; use --no-base and --ldif" ;;
        esac
        printf 'dn: %s\nobjectClass: top\nobjectClass: dcObject\nobjectClass: organization\ndc: %s\no: %s\n' \
            "$_l_suffix" "${_l_rdn#dc=}" "${_l_rdn#dc=}" >"$_l_dir/base.ldif"
        _l_ldifs="$_l_dir/base.ldif$_l_ldifs"
    fi
    while IFS= read -r _l_f; do
        [ -n "$_l_f" ] || continue
        [ -r "$_l_f" ] || fx_die "LDIF file not readable: $_l_f"
        slapadd -f "$_l_conf" -b "$_l_suffix" -l "$_l_f" </dev/null \
            >>"$FX_LOGDIR/slapadd.log" 2>&1 ||
            fx_die "slapadd of $_l_f failed, see slapadd.log"
    done <<FXLDAP_EOF
$_l_ldifs
FXLDAP_EOF
    if [ -n "$_l_user" ]; then chown -R "$_l_user:$_l_user" "$_l_dir"; fi

    # --- start
    LDAP_IPC_URI="ldapi://$(_fx_ldap_urlenc "$_l_dir/ldapi")/"
    set -- slapd -d stats -f "$_l_conf" -h "$LDAP_IPC_URI $_l_scheme://$_l_listen:$_l_port/"
    if [ -n "$_l_user" ]; then set -- "$@" -u "$_l_user" -g "$_l_user"; fi
    fx_start slapd "$@"
    fx_wait_cmd 20 _fx_ldap_ready || fx_die "slapd did not answer on $LDAP_IPC_URI"
    fx_wait_listen "$_l_port" 10 || fx_die "slapd does not listen on port $_l_port"

    LDAP_URI="$_l_scheme://$_l_listen:$_l_port"
    LDAP_BASE=$_l_suffix
    LDAP_BINDDN="cn=admin,$_l_suffix"
    LDAP_BINDPW=$_l_pw
    LDAP_PORT=$_l_port
    {
        echo "URI $LDAP_URI"
        echo "BASE $LDAP_BASE"
        echo "SASL_NOCANON on"
        if [ "$_l_tls" -eq 1 ]; then echo "TLS_CACERT $FX_CA_CERT"; fi
    } >"$_l_dir/ldap.conf"
    LDAPCONF=$_l_dir/ldap.conf
    export LDAP_URI LDAP_IPC_URI LDAP_BASE LDAP_BINDDN LDAP_BINDPW LDAP_PORT LDAPCONF
    if [ "$_l_tls" -eq 1 ]; then
        LDAP_CACERT=$FX_CA_CERT
        LDAPTLS_CACERT=$FX_CA_CERT
        export LDAP_CACERT LDAPTLS_CACERT
    fi
}

# _fx_ldap_apply TOOL [-c] FILE...   helper of fx_ldap_add and fx_ldap_modify
_fx_ldap_apply() {
    _la_tool=$1
    shift
    _la_c=
    _la_rc=0
    if [ "${1:-}" = "-c" ]; then
        _la_c=-c
        shift
    fi
    [ $# -ge 1 ] || fx_die "$_la_tool: no LDIF file given"
    for _la_f; do
        [ -r "$_la_f" ] || fx_die "LDIF file not readable: $_la_f"
        if ! "$_la_tool" -x $_la_c -H "$LDAP_URI" -D "$LDAP_BINDDN" -w "$LDAP_BINDPW" \
                -f "$_la_f" >/dev/null; then
            # without -c the first failure ends everything
            [ -n "$_la_c" ] || return 1
            _la_rc=1
        fi
    done
    return "$_la_rc"
}

# fx_ldap_add [-c] FILE...      ldapadd as the admin DN against the running
#   server, files in the order given.  Stops at the first error and returns 1.
#   With -c, errors do not stop the run (also not within a file); every
#   record that can be added is added, and the status is 1 if anything failed.
fx_ldap_add() { _fx_ldap_apply ldapadd "$@"; }

# fx_ldap_modify [-c] FILE...   the same with ldapmodify: records with
#   changetype add, modify, delete or modrdn.  Without a changetype a record
#   is treated as a modification and is rejected.
fx_ldap_modify() { _fx_ldap_apply ldapmodify "$@"; }

# fx_ldap_search ARGS...   ldapsearch -x -LLL as the admin DN
fx_ldap_search() {
    ldapsearch -x -LLL -H "$LDAP_URI" -D "$LDAP_BINDDN" -w "$LDAP_BINDPW" -b "$LDAP_BASE" "$@"
}

fx_ldap_stop() { fx_stop slapd; }
