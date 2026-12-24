# autopkgtest-helper: throw-away CAs and certificates          -*- sh -*-
#
# Needs openssl in Depends; loading the module checks for it and names the
# missing package.  Everything lives in $FX_CERTDIR below FX_ROOT and
# disappears at teardown.
#
#   fx_ca NAME [--parent CA] [--subject DN] [--days N]
#   fx_cert [options] NAME [SAN...]
#
# fx_cert can also put copies of the files at paths of your choice (--cert-out,
# --key-out, --ca-out); they are reverted at teardown.
#
# A default CA called "ca" is created by the first fx_cert; $FX_CA_CERT is
# the path of its certificate.  More CAs, and intermediate CAs, are made with
# fx_ca, and chosen with fx_cert --ca NAME.  See autopkgtest-helper(7).
#
# LEFT AS EXERCISES FOR A CONTRIBUTOR (nobody needed them yet):
#
#  * Key types: --key rsa:BITS | ec:CURVE | ed25519.  Today every key is RSA
#    2048.  Hints: "openssl req -newkey" takes rsa:N, ed25519, or
#    "ec -pkeyopt ec_paramgen_curve:prime256v1"; the "keyEncipherment" key
#    usage written by fx_cert is only valid for RSA keys and must be left out
#    for the others (strict TLS stacks reject it); the CA key type could
#    become an fx_ca option as well.  EC keys are much faster to generate,
#    which matters for tests that create many certificates.
#
#  * Output formats: --pem (key and certificate in one file, mode 0600),
#    --chain (the certificate followed by the certificates of its issuing
#    intermediates, as most servers want it; needed to make fx_ca --parent
#    really convenient), and --p12 PASSWORD (PKCS#12 for Java and Windows
#    clients, "openssl pkcs12 -export -passout pass:...").  Note that OpenSSL
#    3 writes PKCS#12 with algorithms that older libraries cannot read
#    unless -legacy or explicit -certpbe/-keypbe/-macalg are given.
#
# Copyright 2026 Marc Haber <mh+debian-packages@zugschlus.de>
# SPDX-License-Identifier: GPL-2.0-or-later

# Checked when the module is loaded.
fx_require openssl

# Validity of generated certificates in days; the default CA gets one day
# more so that it always outlives the certificates it signed.
: "${FX_CERT_DAYS:=3}"

# Everything below FX_ROOT; fx_init is idempotent.
fx_init
FX_CERTDIR=$FX_ROOT/certs
[ -d "$FX_CERTDIR" ] || mkdir "$FX_CERTDIR"

# _fx_tls_name NAME: names become file names, keep them boring
_fx_tls_name() {
    case $1 in
        ''|.*|*[!A-Za-z0-9._-]*)
            fx_die "invalid certificate or CA name '$1' (letters, digits, '.', '_' and '-' only)" ;;
    esac
}

# _fx_tls_int OPTION VALUE: VALUE must be a positive integer
_fx_tls_int() {
    case $2 in
        ''|*[!0-9]*) fx_die "$1 needs a positive number, not '$2'" ;;
    esac
    [ "$2" -ge 1 ] || fx_die "$1 needs a positive number, not '$2'"
}

# _fx_tls_dn OPTION VALUE: an openssl subject in the form /C=DE/O=x/CN=y
_fx_tls_dn() {
    case $2 in
        /?*=?*) ;;
        *) fx_die "$1 needs a subject like /O=Example/CN=name, not '$2'" ;;
    esac
}

# _fx_tls_time EPOCH: openssl ca date format
_fx_tls_time() { date -u -d "@$1" +%Y%m%d%H%M%SZ; }

# _fx_tls_cnf CA: write the minimal "openssl ca" configuration of a CA
_fx_tls_cnf() {
    _fx_cadir=$FX_CERTDIR/ca.d/$1
    mkdir -p "$_fx_cadir/newcerts"
    : >"$_fx_cadir/index.txt"
    cat >"$_fx_cadir/ca.cnf" <<EOF
[ca]
default_ca = fxca
[fxca]
database = $_fx_cadir/index.txt
new_certs_dir = $_fx_cadir/newcerts
certificate = $FX_CERTDIR/$1.crt
private_key = $FX_CERTDIR/$1.key
default_md = sha256
policy = fxpolicy
unique_subject = no
rand_serial = yes
copy_extensions = none
[fxpolicy]
commonName = optional
EOF
}

# _fx_tls_sign CA CSR EXTFILE OUT DATEARGS...
#   sign a request with a CA; DATEARGS is "-days N" or "-startdate S -enddate E"
_fx_tls_sign() {
    _fx_sca=$1
    _fx_scsr=$2
    _fx_sext=$3
    _fx_sout=$4
    shift 4
    openssl ca -batch -notext -preserveDN \
        -config "$FX_CERTDIR/ca.d/$_fx_sca/ca.cnf" \
        -in "$_fx_scsr" -extfile "$_fx_sext" -out "$_fx_sout" "$@" \
        >>"$FX_LOGDIR/openssl.log" 2>&1
}

# _fx_tls_ca_exists CA
_fx_tls_ca_exists() { [ -f "$FX_CERTDIR/ca.d/$1/ca.cnf" ]; }

# fx_ca NAME [--parent CA] [--subject DN] [--days N]
#   Create the CA NAME: $FX_CERTDIR/NAME.crt and NAME.key.  Self-signed
#   unless --parent names an existing CA, which makes an intermediate CA.
#   Default subject /CN=autopkgtest-helper test CA NAME, default validity
#   $FX_CERT_DAYS plus one day.
fx_ca() {
    [ $# -ge 1 ] || fx_die "usage: fx_ca NAME [--parent CA] [--subject DN] [--days N]"
    _fx_caname=$1
    shift
    _fx_tls_name "$_fx_caname"
    _fx_capar=
    _fx_casub=
    _fx_cadays=$((FX_CERT_DAYS + 1))
    while [ $# -gt 0 ]; do
        [ $# -ge 2 ] || fx_die "fx_ca: $1 needs an argument"
        case $1 in
            --parent) _fx_capar=$2 ;;
            --subject) _fx_tls_dn "$1" "$2"; _fx_casub=$2 ;;
            --days) _fx_tls_int "$1" "$2"; _fx_cadays=$2 ;;
            *) fx_die "fx_ca: unknown option $1" ;;
        esac
        shift 2
    done
    _fx_tls_create_ca "$_fx_caname" "$_fx_capar" "$_fx_casub" "$_fx_cadays"
}

# (own variable names: it is called from inside fx_cert, which has its own)
# _fx_tls_create_ca NAME PARENT SUBJECT DAYS
_fx_tls_create_ca() {
    _fx_kn=$1
    if _fx_tls_ca_exists "$_fx_kn" || [ -e "$FX_CERTDIR/$_fx_kn.crt" ]; then
        fx_die "CA or certificate '$_fx_kn' exists already"
    fi
    if [ -n "$2" ] && ! _fx_tls_ca_exists "$2"; then
        fx_die "parent CA '$2' does not exist; create it with fx_ca first"
    fi
    _fx_ksub=$3
    if [ -z "$_fx_ksub" ]; then
        if [ "$_fx_kn" = ca ]; then
            _fx_ksub="/CN=autopkgtest-helper test CA"
        else
            _fx_ksub="/CN=autopkgtest-helper test CA $_fx_kn"
        fi
    fi
    if [ -z "$2" ]; then
        openssl req -x509 -newkey rsa:2048 -nodes -days "$4" \
            -keyout "$FX_CERTDIR/$_fx_kn.key" -out "$FX_CERTDIR/$_fx_kn.crt" \
            -subj "$_fx_ksub" \
            -addext "basicConstraints=critical,CA:TRUE" \
            -addext "keyUsage=critical,keyCertSign,cRLSign" \
            >>"$FX_LOGDIR/openssl.log" 2>&1 ||
            fx_die "creating CA $_fx_kn failed, see openssl.log"
    else
        printf '%s\n' "basicConstraints=critical,CA:TRUE" \
            "keyUsage=critical,keyCertSign,cRLSign" \
            "subjectKeyIdentifier=hash" \
            "authorityKeyIdentifier=keyid" >"$FX_CERTDIR/$_fx_kn.ext"
        openssl req -new -newkey rsa:2048 -nodes \
            -keyout "$FX_CERTDIR/$_fx_kn.key" -out "$FX_CERTDIR/$_fx_kn.csr" \
            -subj "$_fx_ksub" >>"$FX_LOGDIR/openssl.log" 2>&1 ||
            fx_die "creating key for CA $_fx_kn failed, see openssl.log"
        _fx_tls_sign "$2" "$FX_CERTDIR/$_fx_kn.csr" "$FX_CERTDIR/$_fx_kn.ext" \
            "$FX_CERTDIR/$_fx_kn.crt" -days "$4" ||
            fx_die "signing CA $_fx_kn with $2 failed, see openssl.log"
    fi
    chmod 644 "$FX_CERTDIR/$_fx_kn.crt"
    chmod 600 "$FX_CERTDIR/$_fx_kn.key"
    _fx_tls_cnf "$_fx_kn"
}

# _fx_tls_outpath OPTION PATH: an absolute path that is not a directory
_fx_tls_outpath() {
    case $2 in
        /*) ;;
        *) fx_die "$1 needs an absolute path, not '$2'" ;;
    esac
    [ ! -d "$2" ] || fx_die "$1: '$2' is a directory"
}

# _fx_tls_put SRC DEST MODE [OWNER[:GROUP]]
#   like fx_install, but DEST is created afresh with mode 0600, so that a key
#   is never readable through the permissions of a file that was there before
_fx_tls_put() {
    _fx_mkparents "$(dirname "$2")"
    fx_backup "$2"
    rm -f "$2" || fx_die "cannot replace $2"
    ( umask 077 && cp "$1" "$2" ) || fx_die "cannot write $2"
    if [ -n "${4:-}" ]; then
        chown "$4" "$2" || fx_die "cannot give $2 to '$4'"
    fi
    chmod "$3" "$2"
}

# fx_cert [options] NAME [SAN...]
#   Create $FX_CERTDIR/NAME.crt and NAME.key.
#   --server        server certificate (extended key usage serverAuth)
#   --client        client certificate (clientAuth); both options together,
#                   and neither, give a certificate for both purposes
#   --subject DN    subject, default /CN=NAME
#   --days N        validity in days from now, default $FX_CERT_DAYS (3)
#   --expired       already expired: valid for the --days that ended
#                   one day ago
#   --not-yet-valid valid for --days, starting two days from now
#   --ca NAME       sign with the CA NAME, default "ca" (made on first use)
#   --owner U[:G]   give the key to user U (and group G, readable then);
#                   default root:root, mode 0600
#   --cert-out PATH also install the certificate at PATH (mode 0644)
#   --key-out PATH  also install the key at PATH (mode and owner as for
#                   NAME.key, see --owner)
#   --ca-out PATH   also install the certificate of the signing CA at PATH
#                   (mode 0644)
#                   PATHs must be absolute.  Missing directories are created;
#                   at teardown, what was there before is restored.
#   SAN entries look like DNS:host, IP:1.2.3.4 or email:a@b.example.  The
#   default is DNS:localhost IP:127.0.0.1 IP:::1 plus the host's own
#   hostname and FQDN, except for --client alone, which gets none.
fx_cert() {
    _fx_srv=0
    _fx_cli=0
    _fx_sub=
    _fx_days=$FX_CERT_DAYS
    _fx_state=now
    _fx_ca=ca
    _fx_own=
    _fx_ocrt=
    _fx_okey=
    _fx_oca=
    while [ $# -gt 0 ]; do
        case $1 in
            --server) _fx_srv=1; shift; continue ;;
            --client) _fx_cli=1; shift; continue ;;
            --expired) _fx_state=expired; shift; continue ;;
            --not-yet-valid) _fx_state=future; shift; continue ;;
            --subject|--days|--ca|--owner|--cert-out|--key-out|--ca-out)
                [ $# -ge 2 ] || fx_die "fx_cert: $1 needs an argument" ;;
            --) shift; break ;;
            -*) fx_die "fx_cert: unknown option $1" ;;
            *) break ;;
        esac
        case $1 in
            --subject) _fx_tls_dn "$1" "$2"; _fx_sub=$2 ;;
            --days) _fx_tls_int "$1" "$2"; _fx_days=$2 ;;
            --ca) _fx_ca=$2 ;;
            --owner) _fx_own=$2 ;;
            --cert-out) _fx_tls_outpath "$1" "$2"; _fx_ocrt=$2 ;;
            --key-out) _fx_tls_outpath "$1" "$2"; _fx_okey=$2 ;;
            --ca-out) _fx_tls_outpath "$1" "$2"; _fx_oca=$2 ;;
        esac
        shift 2
    done
    [ $# -ge 1 ] || fx_die "usage: fx_cert [options] NAME [SAN...]"
    _fx_cn=$1
    shift
    if { [ -n "$_fx_okey" ] &&
            { [ "$_fx_okey" = "$_fx_ocrt" ] || [ "$_fx_okey" = "$_fx_oca" ]; }; } ||
        { [ -n "$_fx_ocrt" ] && [ "$_fx_ocrt" = "$_fx_oca" ]; }; then
        fx_die "fx_cert: --cert-out, --key-out and --ca-out need different paths"
    fi
    _fx_tls_name "$_fx_cn"
    _fx_tls_name "$_fx_ca"
    if [ "$_fx_cn" = ca ]; then
        fx_die "the name 'ca' is reserved for the default CA"
    fi
    if _fx_tls_ca_exists "$_fx_cn"; then
        fx_die "'$_fx_cn' is the name of a CA; choose another name for the certificate"
    fi
    if [ -z "$_fx_sub" ]; then _fx_sub=/CN=$_fx_cn; fi

    # which purposes: none given means both
    if [ "$_fx_srv" -eq 0 ] && [ "$_fx_cli" -eq 0 ]; then
        _fx_srv=1
        _fx_cli=1
    fi
    _fx_eku=
    if [ "$_fx_srv" -eq 1 ]; then _fx_eku=serverAuth; fi
    if [ "$_fx_cli" -eq 1 ]; then _fx_eku="${_fx_eku:+$_fx_eku,}clientAuth"; fi

    # subject alternative names
    if [ $# -eq 0 ] && [ "$_fx_srv" -eq 1 ]; then
        set -- DNS:localhost IP:127.0.0.1 IP:::1
        # libldap and others canonicalise "localhost" by reverse lookup, so
        # the host's own names must be valid as well.
        for _fx_h in "$(hostname 2>/dev/null || true)" "$(hostname -f 2>/dev/null || true)"; do
            case $_fx_h in
                ''|*[!A-Za-z0-9.-]*|localhost) ;;
                *) set -- "$@" "DNS:$_fx_h" ;;
            esac
        done
    fi
    _fx_san=
    for _fx_s; do
        _fx_san="$_fx_san,$_fx_s"
    done
    _fx_san=${_fx_san#,}

    # the CA; only the default one is made on demand
    if ! _fx_tls_ca_exists "$_fx_ca"; then
        [ "$_fx_ca" = ca ] ||
            fx_die "CA '$_fx_ca' does not exist; create it with fx_ca first"
        _fx_tls_create_ca ca "" "" $((FX_CERT_DAYS + 1))
    fi
    if [ "$_fx_ca" = ca ]; then
        FX_CA_CERT=$FX_CERTDIR/ca.crt
        export FX_CA_CERT
    fi

    # validity
    _fx_now=$(date +%s)
    case $_fx_state in
        now) _fx_dates="-days $_fx_days" ;;
        expired)
            _fx_end=$((_fx_now - 86400))
            _fx_dates="-startdate $(_fx_tls_time $((_fx_end - _fx_days * 86400))) -enddate $(_fx_tls_time "$_fx_end")" ;;
        future)
            _fx_start=$((_fx_now + 2 * 86400))
            _fx_dates="-startdate $(_fx_tls_time "$_fx_start") -enddate $(_fx_tls_time $((_fx_start + _fx_days * 86400)))" ;;
    esac

    # the request and the extensions
    {
        if [ -n "$_fx_san" ]; then printf '%s\n' "subjectAltName=$_fx_san"; fi
        printf '%s\n' "basicConstraints=CA:FALSE" \
            "keyUsage=digitalSignature,keyEncipherment" \
            "extendedKeyUsage=$_fx_eku" \
            "subjectKeyIdentifier=hash" \
            "authorityKeyIdentifier=keyid"
    } >"$FX_CERTDIR/$_fx_cn.ext"
    openssl req -new -newkey rsa:2048 -nodes \
        -keyout "$FX_CERTDIR/$_fx_cn.key" -out "$FX_CERTDIR/$_fx_cn.csr" \
        -subj "$_fx_sub" >>"$FX_LOGDIR/openssl.log" 2>&1 ||
        fx_die "creating key for $_fx_cn failed, see openssl.log"
    # $_fx_dates is deliberately unquoted: it holds several words
    # shellcheck disable=SC2086
    _fx_tls_sign "$_fx_ca" "$FX_CERTDIR/$_fx_cn.csr" "$FX_CERTDIR/$_fx_cn.ext" \
        "$FX_CERTDIR/$_fx_cn.crt" $_fx_dates ||
        fx_die "signing certificate for $_fx_cn failed, see openssl.log"
    chmod 644 "$FX_CERTDIR/$_fx_cn.crt"
    chmod 600 "$FX_CERTDIR/$_fx_cn.key"
    _fx_kmode=600
    if [ -n "$_fx_own" ]; then
        chown "$_fx_own" "$FX_CERTDIR/$_fx_cn.key" ||
            fx_die "cannot give the key to '$_fx_own' (needs root, and the user and group must exist)"
        # with a group, the group may read the key too
        case $_fx_own in *:?*) _fx_kmode=640; chmod 640 "$FX_CERTDIR/$_fx_cn.key" ;; esac
    fi

    # copies where the caller wants them
    if [ -n "$_fx_ocrt" ]; then _fx_tls_put "$FX_CERTDIR/$_fx_cn.crt" "$_fx_ocrt" 644; fi
    if [ -n "$_fx_okey" ]; then
        _fx_tls_put "$FX_CERTDIR/$_fx_cn.key" "$_fx_okey" "$_fx_kmode" "$_fx_own"
    fi
    if [ -n "$_fx_oca" ]; then _fx_tls_put "$FX_CERTDIR/$_fx_ca.crt" "$_fx_oca" 644; fi
}
