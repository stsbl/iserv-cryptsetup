#!/bin/sh
# Exercise the keyscript with a real GnuPG extra socket and no remote secret key.
set -eu

root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
sandbox=$(mktemp -d)
relay=
tunnel=
cleanup()
{
        if [ -n "$relay" ]; then
                exec 3>&-
                kill "$relay" 2>/dev/null || :
                wait "$relay" 2>/dev/null || :
        fi
        if [ -n "$tunnel" ]; then
                kill "$tunnel" 2>/dev/null || :
                wait "$tunnel" 2>/dev/null || :
        fi
        gpgconf --homedir "$sandbox/client" --kill gpg-agent
        rm -rf "$sandbox"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

umask 077
export CRYPTSETUP_RUN_DIR="$sandbox/run"
mkdir -p "$sandbox/client" "$sandbox/server" "$CRYPTSETUP_RUN_DIR/user/0"
gpg --homedir "$sandbox/client" --batch --pinentry-mode loopback --passphrase '' \
        --quick-generate-key 'Initramfs acceptance test' rsa2048 encr 0
gpg --homedir "$sandbox/client" --export > "$sandbox/public.gpg"
gpg --homedir "$sandbox/server" --batch --import "$sandbox/public.gpg"
printf 'sample-key\000with-binary-data\n' > "$sandbox/key"
gpg --homedir "$sandbox/client" --batch --trust-model always \
        --recipient 'Initramfs acceptance test' --output "$sandbox/server/key.gpg" \
        --encrypt "$sandbox/key"
extra_socket=$(gpgconf --homedir "$sandbox/client" --list-dirs agent-extra-socket)
remote_socket="$CRYPTSETUP_RUN_DIR/user/0/S.cryptgnupg-agent"
# Emulate the SSH reverse TCP forward to the local GnuPG extra socket.
socat TCP4-LISTEN:29418,bind=127.0.0.1,reuseaddr,fork "UNIX-CONNECT:$extra_socket" &
tunnel=$!
mkfifo "$sandbox/ssh-stdin"
# Opening the write side unblocks the relay's read-only open. The file
# descriptor stays with the test, as SSH keeps stdin open in production.
"$root/sbin/cryptsetup-unlock-mode" agent-relay < "$sandbox/ssh-stdin" &
relay=$!
exec 3>"$sandbox/ssh-stdin"
for _ in 1 2 3 4 5; do
        [ ! -S "$remote_socket" ] || break
        sleep 0.2
done
kill -0 "$tunnel"
kill -0 "$relay"
"$root/sbin/cryptsetup-unlock-mode" agent
"$root/system-root/lib/cryptsetup/scripts/decrypt_gnupg_sc" "$sandbox/server/key.gpg" > "$sandbox/actual"
cmp "$sandbox/key" "$sandbox/actual"
[ ! -d "$sandbox/server/private-keys-v1.d" ] || [ -z "$(ls -A "$sandbox/server/private-keys-v1.d")" ]
exec 3>&-
wait "$relay"
relay=
[ ! -S "$remote_socket" ]
echo '[forwarded-agent] Passed'
