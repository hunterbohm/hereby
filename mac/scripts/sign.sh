#!/bin/bash
# Usage: sign.sh PATH IDENTIFIER
# Signs an app bundle or a bare binary with the local signing certificate.
set -euo pipefail
umask 077
target="$1"
identifier="$2"
# The folder keeps its name from before the rename: the identity in it is what source builds' permissions are keyed to.
signing_dir="${LML_SIGNING_DIR:-$HOME/.config/live-meeting/signing}"
identity_name="LiveMeetingListener Local Signing"
# macOS's own LibreSSL, not whatever openssl is first in PATH: `security import` rejects the PKCS12 that OpenSSL 3 or
# later writes by default ("MAC verification failed"), and the legacy flags OpenSSL needs do not exist in LibreSSL.
openssl=/usr/bin/openssl

# TCC keys the microphone, system audio, and Full Disk Access grants to the designated requirement.
# An ad hoc signature's requirement is its cdhash, which changes on every build; a fixed certificate's is not.
# With an argument, its scratch folder goes inside that folder, which the caller's EXIT trap already removes.
make_identity() {
    mkdir -p "$signing_dir"; chmod 700 "$signing_dir"
    if [[ -n "${1:-}" ]]; then scratch="$(mktemp -d "$1/identity.XXXXXX")"
    else scratch="$(mktemp -d)"; trap 'rm -rf "$scratch"' EXIT; fi
    printf '%s' "$("$openssl" rand -hex 24)" > "$scratch/pass"
    cat > "$scratch/cert.cnf" <<EOF
[req]
distinguished_name=dn
x509_extensions=ext
prompt=no
[dn]
CN=$identity_name
[ext]
basicConstraints=critical,CA:false
keyUsage=critical,digitalSignature
extendedKeyUsage=critical,codeSigning
EOF
    "$openssl" req -x509 -newkey rsa:3072 -nodes -days 7300 -config "$scratch/cert.cnf" -keyout "$scratch/key.pem" -out "$scratch/cert.pem" 2>/dev/null
    "$openssl" pkcs12 -export -inkey "$scratch/key.pem" -in "$scratch/cert.pem" -name "$identity_name" -passout "file:$scratch/pass" -out "$scratch/identity.p12"
    mv "$scratch/pass" "$signing_dir/identity.pass"
    mv "$scratch/identity.p12" "$signing_dir/identity.p12"
    rm -rf "$scratch"
    [[ -n "${1:-}" ]] || trap - EXIT
}
if [[ ! -f "$signing_dir/identity.p12" ]]; then make_identity; made=1; fi

searchlist=()
while IFS= read -r line; do
    line="${line#"${line%%[![:space:]]*}"}"; line="${line#\"}"; line="${line%\"}"
    [[ -n "$line" ]] && searchlist+=("$line")
done < <(security list-keychains -d user)
if [[ ${#searchlist[@]} -eq 0 ]]; then
    printf 'Could not read the keychain search list.\n' >&2
    exit 1
fi
keychain_dir="$(mktemp -d)"
keychain="$keychain_dir/lml-signing.keychain-db"
keychain_pass="$("$openssl" rand -hex 16)"
cleanup() {
    security delete-keychain "$keychain" 2>/dev/null || true
    security list-keychains -d user -s "${searchlist[@]}"
    rm -rf "$keychain_dir"
}
trap cleanup EXIT
security create-keychain -p "$keychain_pass" "$keychain"
security list-keychains -d user -s "${searchlist[@]}" "$keychain"
security unlock-keychain -p "$keychain_pass" "$keychain"
security set-keychain-settings "$keychain"
import_identity() {
    local pass
    pass="$(cat "$signing_dir/identity.pass")"
    security import "$signing_dir/identity.p12" -k "$keychain" -P "$pass" -T /usr/bin/codesign 2>"$keychain_dir/import.err" >/dev/null
}
# Older versions of this script saved a PKCS12 from Homebrew's OpenSSL, which `security import` always rejects with
# "MAC verification failed". Such an identity never signed anything, so no permission is keyed to it: set it aside and
# make a new one, once. Any other import error stops here, so a valid identity is never replaced.
if ! import_identity; then
    cat "$keychain_dir/import.err" >&2
    # Only replace an older Homebrew OpenSSL PKCS12 that the exact saved password (including any extra lines) still
    # decrypts under openssl; a wrong or multi-line hand-edited identity.pass fails openssl too and stops safely.
    saved_pass="$(cat "$signing_dir/identity.pass")"
    [[ -z "${made:-}" ]] && grep -q "MAC verification failed" "$keychain_dir/import.err" \
        && HERE_P12_PASS="$saved_pass" "$openssl" pkcs12 -in "$signing_dir/identity.p12" -passin env:HERE_P12_PASS -noout 2>/dev/null || exit 1
    stamp="$(date +%Y%m%d%H%M%S)"
    mv "$signing_dir/identity.p12" "$signing_dir/identity.p12.unusable-$stamp"
    mv "$signing_dir/identity.pass" "$signing_dir/identity.pass.unusable-$stamp" 2>/dev/null || true
    printf 'The saved signing identity would not import; made a new one.\n' >&2
    make_identity "$keychain_dir"
    import_identity || { cat "$keychain_dir/import.err" >&2; exit 1; }
fi
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$keychain_pass" "$keychain" >/dev/null
identity="$(security find-identity -p codesigning "$keychain" | awk -v name="\"$identity_name\"" 'index($0, name) { print $2; exit }')"
codesign --force --keychain "$keychain" --sign "$identity" --identifier "$identifier" "$target"
