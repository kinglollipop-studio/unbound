#!/usr/bin/env bash
# Sign an Unbound server release manifest, or print a key-rotation proof, with
# an explicit Ed25519 private key. No network access is used.
#
# Usage:
#   sign-server-release.sh [--replace] <private-key.pem> <staging-directory>
#   sign-server-release.sh [--replace] <private-key.pem> <manifest.json> <signature-file>
#   sign-server-release.sh rotate <private-key.pem> <generation> <successor-public.pem>
#
# With a staging directory, this reads <staging-directory>/server-release.json
# and writes the exact 64-byte Ed25519 detached signature to
# <staging-directory>/server-release.sig. An existing output is never replaced
# unless it is a regular file containing the same signature bytes (an
# idempotent re-sign), or --replace is given explicitly. Symlink outputs are
# refused unless --replace replaces the link itself.
#
# rotate prints one JSON object:
#   {"key":"<base64 raw 32-byte successor key>","signature":"<base64 raw 64-byte signature>"}
# The previous key signs the exact ASCII bytes:
#   Unbound server release key <N>\n<base64 raw 32-byte successor key>\n
#
# OpenSSL 3 is required. Resolution order is --openssl PATH, UNBOUND_OPENSSL,
# OPENSSL, Homebrew's openssl@3 paths, then OpenSSL 3 found on PATH or /usr/bin.
# Nothing is installed.
set -euo pipefail
umask 077

prog=${0##*/}

die() {
    printf '%s: %s\n' "$prog" "$*" >&2
    exit 1
}

usage() {
    cat <<EOF
Usage:
  $prog [--replace] <private-key.pem> <staging-directory>
  $prog [--replace] <private-key.pem> <manifest.json> <signature-file>
  $prog rotate <private-key.pem> <generation> <successor-public.pem>
EOF
}

read_uid_mode() {
    if [[ $(uname -s) == Darwin ]]; then
        stat -f '%u %Lp' "$1"
    else
        stat -c '%u %a' "$1"
    fi
}

check_openssl() {
    local candidate=$1 version major
    [[ -n $candidate && -f $candidate && -x $candidate ]] || return 1
    version=$("$candidate" version </dev/null 2>/dev/null) || return 1
    [[ $version == OpenSSL\ * ]] || return 1
    major=${version#OpenSSL }
    major=${major%%.*}
    [[ $major =~ ^[0-9]+$ ]] || return 1
    (( major >= 3 )) || return 1
    printf '%s\n' "$candidate"
}

check_ed25519_der() {
    local der=$1 size prefix
    size=$(wc -c <"$der" | tr -d ' ')
    [[ $size == 44 ]] || return 1
    prefix=$(od -An -tx1 -N12 "$der" | tr -d ' \n') || return 1
    [[ $prefix == 302a300506032b6570032100 ]]
}

validate_private_key() {
    local key=$1 info uid mode
    [[ -f $key && ! -L $key ]] ||
        die "the private key must be a regular, non-symlink file: $key"
    info=$(read_uid_mode "$key") || die "could not inspect the private key: $key"
    read -r uid mode <<<"$info"
    [[ $uid == "$(id -u)" ]] || die "the private key is not owned by you: $key"
    [[ $mode =~ ^[0-7]+$ ]] || die "could not read the private key mode: $key"
    (( (8#$mode & 077) == 0 )) ||
        die "the private key must not be accessible by group or others (chmod 600): $key"
}

derive_private_public() {
    local key=$1 der=$2
    "$openssl_bin" pkey -in "$key" -pubout -outform DER </dev/null >"$der" 2>/dev/null ||
        return 1
    check_ed25519_der "$der"
}

make_workdir() {
    local base=${TMPDIR:-/tmp}
    while [[ $base == */ && $base != / ]]; do
        base=${base%/}
    done
    mktemp -d "$base/unbound-sign.XXXXXX"
}

openssl_path=${UNBOUND_OPENSSL:-${OPENSSL:-}}
declare -a args=()
while (($#)); do
    case $1 in
        --openssl)
            (($# >= 2)) || die "--openssl needs a path"
            openssl_path=$2
            shift 2
            ;;
        -h|--help) usage; exit 0 ;;
        --)
            shift
            while (($#)); do
                args+=("$1")
                shift
            done
            ;;
        *)
            args+=("$1")
            shift
            ;;
    esac
done
if ((${#args[@]})); then
    set -- "${args[@]}"
else
    set --
fi

(($# >= 1)) || { usage >&2; exit 2; }

if [[ -n $openssl_path ]]; then
    openssl_bin=$(check_openssl "$openssl_path") ||
        die "not an OpenSSL 3 binary: $openssl_path"
else
    openssl_bin=
    for candidate in \
        "${HOMEBREW_PREFIX:-}/opt/openssl@3/bin/openssl" \
        /opt/homebrew/opt/openssl@3/bin/openssl \
        /usr/local/opt/openssl@3/bin/openssl \
        /opt/homebrew/bin/openssl \
        /usr/local/bin/openssl \
        /usr/bin/openssl \
        /bin/openssl; do
        [[ -n $candidate ]] || continue
        if openssl_bin=$(check_openssl "$candidate"); then
            break
        fi
        openssl_bin=
    done
    if [[ -z $openssl_bin ]]; then
        path_openssl=$(command -v openssl 2>/dev/null || true)
        if [[ -n $path_openssl ]]; then
            openssl_bin=$(check_openssl "$path_openssl" || true)
        fi
    fi
    [[ -n $openssl_bin ]] ||
        die "OpenSSL 3 was not found; set UNBOUND_OPENSSL to an OpenSSL 3 binary (Homebrew openssl@3 is checked at /opt/homebrew/opt/openssl@3/bin/openssl and /usr/local/opt/openssl@3/bin/openssl)"
fi

work=
sig_tmp=
cleanup() {
    [[ -z ${sig_tmp:-} ]] || rm -f "$sig_tmp"
    [[ -z ${work:-} ]] || rm -rf "$work"
}
trap cleanup EXIT

if [[ $1 == rotate || $1 == --rotate ]]; then
    shift
    (($# == 3)) || { usage >&2; exit 2; }
    key=$1
    generation=$2
    successor=$3
    [[ $generation =~ ^[1-9][0-9]{0,8}$ ]] ||
        die "generation must be a positive decimal integer without leading zeros: $generation"
    validate_private_key "$key"
    [[ -f $successor && ! -L $successor ]] ||
        die "the successor public key must be a regular, non-symlink file: $successor"
    work=$(make_workdir) || die "could not create a temporary directory"
    derive_private_public "$key" "$work/previous.der" ||
        die "the private key is not a readable Ed25519 key: $key"
    "$openssl_bin" pkey -pubin -in "$successor" -inform PEM -outform DER \
        </dev/null >"$work/successor.der" 2>/dev/null ||
        die "the successor public key is not a valid PEM public key: $successor"
    check_ed25519_der "$work/successor.der" ||
        die "the successor public key must be an Ed25519 public key: $successor"
    raw_key=$(tail -c 32 "$work/successor.der" | "$openssl_bin" base64 -A) ||
        die "could not encode the successor public key"
    [[ ${#raw_key} == 44 && $raw_key == *= && $raw_key != *[!A-Za-z0-9+/=]* ]] ||
        die "the successor public key encoding is invalid"
    printf 'Unbound server release key %s\n%s\n' "$generation" "$raw_key" >"$work/proof" ||
        die "could not write the rotation statement"
    "$openssl_bin" pkeyutl -sign -inkey "$key" -rawin -in "$work/proof" \
        -out "$work/signature" </dev/null >/dev/null 2>&1 ||
        die "OpenSSL could not sign the rotation statement with $key"
    signature_size=$(wc -c <"$work/signature" | tr -d ' ')
    [[ $signature_size == 64 ]] ||
        die "OpenSSL did not produce a 64-byte Ed25519 signature"
    "$openssl_bin" pkeyutl -verify -pubin -inkey "$work/previous.der" -keyform DER \
        -rawin -in "$work/proof" -sigfile "$work/signature" </dev/null >/dev/null 2>&1 ||
        die "the rotation signature did not verify"
    raw_signature=$("$openssl_bin" base64 -A -in "$work/signature") ||
        die "could not encode the rotation signature"
    [[ ${#raw_signature} == 88 && $raw_signature == *== &&
       $raw_signature != *[!A-Za-z0-9+/=]* ]] ||
        die "the rotation signature encoding is invalid"
    printf '{"key":"%s","signature":"%s"}\n' "$raw_key" "$raw_signature"
    exit 0
fi

if [[ $1 == sign ]]; then
    shift
fi

replace=0
declare -a positional=()
for arg in "$@"; do
    case $arg in
        --replace) replace=1 ;;
        --*) die "unknown option: $arg" ;;
        *) positional+=("$arg") ;;
    esac
done
((${#positional[@]} == 2 || ${#positional[@]} == 3)) || { usage >&2; exit 2; }

key=${positional[0]}
if ((${#positional[@]} == 2)); then
    staging=${positional[1]}
    [[ -d $staging && ! -L $staging ]] ||
        die "the staging directory must exist and must not be a symlink: $staging"
    manifest="$staging/server-release.json"
    output="$staging/server-release.sig"
else
    manifest=${positional[1]}
    output=${positional[2]}
fi

validate_private_key "$key"
[[ -f $manifest && ! -L $manifest ]] ||
    die "the manifest must be a regular, non-symlink file: $manifest"
manifest_size=$(wc -c <"$manifest" | tr -d ' ')
[[ $manifest_size =~ ^[0-9]+$ ]] && (( manifest_size > 0 && manifest_size <= 65536 )) ||
    die "the manifest must be between 1 and 65536 bytes: $manifest"

[[ -n $output && $output != */ ]] || die "give a signature file path, not a directory: $output"
case $output in
    */*)
        output_directory=${output%/*}
        [[ -n $output_directory ]] || output_directory=/
        ;;
    *) output_directory=. ;;
esac
[[ -d $output_directory && ! -L $output_directory ]] ||
    die "the signature directory must exist and must not be a symlink: $output_directory"

if [[ -e $output || -L $output ]]; then
    if [[ $output -ef $key || $output -ef $manifest ]]; then
        die "refusing to write the signature over the private key or manifest: $output"
    fi
fi

work=$(make_workdir) || die "could not create a temporary directory"
derive_private_public "$key" "$work/public.der" ||
    die "the private key is not a readable Ed25519 key: $key"

sig_tmp=$(mktemp "$output_directory/.server-release.sig.XXXXXX") ||
    die "could not create a temporary file in $output_directory"
"$openssl_bin" pkeyutl -sign -inkey "$key" -rawin -in "$manifest" -out "$sig_tmp" \
    </dev/null >/dev/null 2>&1 ||
    die "OpenSSL could not sign $manifest with $key"
signature_size=$(wc -c <"$sig_tmp" | tr -d ' ')
[[ $signature_size == 64 ]] || die "OpenSSL did not produce a 64-byte Ed25519 signature"
"$openssl_bin" pkeyutl -verify -pubin -inkey "$work/public.der" -keyform DER \
    -rawin -in "$manifest" -sigfile "$sig_tmp" </dev/null >/dev/null 2>&1 ||
    die "the generated signature did not verify"
chmod 644 "$sig_tmp" || die "could not set the signature mode"

if [[ -e $output || -L $output ]]; then
    if (( replace )); then
        [[ ! -d $output ]] || die "cannot replace a directory with a signature: $output"
        if [[ $output -ef $key || $output -ef $manifest ]]; then
            die "refusing to write the signature over the private key or manifest: $output"
        fi
        mv -f "$sig_tmp" "$output" || die "could not replace $output"
        sig_tmp=
    else
        [[ ! -L $output ]] ||
            die "refusing to overwrite a symlink: $output (use --replace to replace the link)"
        [[ -f $output ]] ||
            die "refusing to overwrite a non-regular file: $output (use --replace)"
        cmp -s "$sig_tmp" "$output" ||
            die "refusing to overwrite an existing different signature: $output (use --replace)"
        rm -f "$sig_tmp"
        sig_tmp=
    fi
else
    if ! ln "$sig_tmp" "$output" 2>/dev/null; then
        if [[ -e $output || -L $output ]]; then
            die "refusing to overwrite an existing path: $output"
        fi
        die "could not create $output"
    fi
    rm -f "$sig_tmp"
    sig_tmp=
fi
