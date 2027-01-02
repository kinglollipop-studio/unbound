#!/usr/bin/env bash
# Create a new Ed25519 Unbound server release private key at an explicit
# absolute path inside an existing owner-only directory, and print only its
# public key. The private key is never printed, and an existing path is never
# overwritten.
#
# Usage:
#   create-server-release-key.sh [--base64 | --both] [--openssl PATH] /abs/path/private-key.pem
#
# Output:
#   default        PEM public key
#   --base64       raw 32-byte public key as one line of base64
#   --both         PEM public key, then raw base64 on the next line
#
# OpenSSL 3 is required because Apple's /usr/bin/openssl (LibreSSL) does not
# support Ed25519 with pkeyutl. Set UNBOUND_OPENSSL (or OPENSSL, or --openssl)
# to an explicit OpenSSL 3 binary. Otherwise this script checks Homebrew's
# openssl@3 locations (/opt/homebrew and /usr/local) before OpenSSL 3 on PATH.
# It never installs anything.
set -euo pipefail
umask 077

prog=${0##*/}

die() {
    printf '%s: %s\n' "$prog" "$*" >&2
    exit 1
}

usage() {
    printf 'Usage: %s [--base64 | --both] [--openssl PATH] /absolute/path/private-key.pem\n' "$prog"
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

output_mode=pem
openssl_path=${UNBOUND_OPENSSL:-${OPENSSL:-}}

while (($#)); do
    case $1 in
        --pem) output_mode=pem; shift ;;
        --base64|--raw-base64|--raw) output_mode=base64; shift ;;
        --both) output_mode=both; shift ;;
        --openssl)
            (($# >= 2)) || die "--openssl needs a path"
            openssl_path=$2
            shift 2
            ;;
        -h|--help) usage; exit 0 ;;
        --) shift; break ;;
        -*) die "unknown option: $1" ;;
        *) break ;;
    esac
done

(($# == 1)) || { usage >&2; exit 2; }
dest=$1
[[ $dest == /* ]] || die "the private key path must be absolute: $dest"
case $dest in
    */|*/.|*/..) die "give a file path, not a directory: $dest" ;;
esac
directory=${dest%/*}
[[ -n $directory ]] || directory=/
[[ -d $directory && ! -L $directory ]] ||
    die "the destination directory must exist and must not be a symlink: $directory"

user_id=$(id -u)
directory_info=$(read_uid_mode "$directory") || die "could not inspect directory: $directory"
read -r directory_uid directory_mode <<<"$directory_info"
[[ $directory_uid == "$user_id" ]] || die "the destination directory is not owned by you: $directory"
[[ $directory_mode =~ ^[0-7]+$ ]] || die "could not read the destination directory mode: $directory"
(( (8#$directory_mode & 077) == 0 )) ||
    die "the destination directory must be owner-only (for example chmod 700): $directory"

if [[ -e $dest || -L $dest ]]; then
    die "refusing to overwrite existing path: $dest"
fi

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

private_tmp=
der_tmp=
cleanup() {
    [[ -z ${private_tmp:-} ]] || rm -f "$private_tmp"
    [[ -z ${der_tmp:-} ]] || rm -f "$der_tmp"
}
trap cleanup EXIT

private_tmp=$(mktemp "$directory/.server-release-key.XXXXXX") ||
    die "could not create a temporary file in $directory"
der_tmp=$(mktemp "$directory/.server-release-pub.XXXXXX") ||
    die "could not create a temporary file in $directory"

"$openssl_bin" genpkey -algorithm Ed25519 -out "$private_tmp" </dev/null >/dev/null 2>&1 ||
    die "OpenSSL could not generate an Ed25519 key in $directory"
chmod 600 "$private_tmp" || die "could not set the private key mode"

"$openssl_bin" pkey -in "$private_tmp" -pubout -outform DER </dev/null >"$der_tmp" 2>/dev/null ||
    die "OpenSSL could not derive the public key"
der_size=$(wc -c <"$der_tmp" | tr -d ' ')
[[ $der_size == 44 ]] || die "the generated key is not an Ed25519 key"
der_prefix=$(od -An -tx1 -N12 "$der_tmp" | tr -d ' \n')
[[ $der_prefix == 302a300506032b6570032100 ]] ||
    die "the generated key is not an Ed25519 key"

raw_b64=$(tail -c 32 "$der_tmp" | "$openssl_bin" base64 -A) ||
    die "could not encode the public key"
[[ ${#raw_b64} == 44 && $raw_b64 == *= ]] ||
    die "the generated public key encoding is invalid"

pub_pem=$("$openssl_bin" pkey -in "$private_tmp" -pubout </dev/null 2>/dev/null) ||
    die "could not read the public key"
[[ $pub_pem == "-----BEGIN PUBLIC KEY-----"*"-----END PUBLIC KEY-----"* ]] ||
    die "the generated public key PEM is invalid"

# ln refuses to replace an existing path and is atomic, so even a race cannot
# overwrite or follow a symlink at the destination.
if ! ln "$private_tmp" "$dest" 2>/dev/null; then
    if [[ -e $dest || -L $dest ]]; then
        die "refusing to overwrite existing path: $dest"
    fi
    die "could not create $dest"
fi

rm -f "$private_tmp"
private_tmp=
rm -f "$der_tmp"
der_tmp=

case $output_mode in
    pem) printf '%s\n' "$pub_pem" ;;
    base64) printf '%s\n' "$raw_b64" ;;
    both) printf '%s\n%s\n' "$pub_pem" "$raw_b64" ;;
esac
