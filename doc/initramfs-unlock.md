# Unlocking disks during boot

Connect as root to the initramfs SSH service. The unlock mode defaults to
`smartcard` at each boot.

## Switch to LUKS passphrases

Run these commands in the initramfs shell.

```sh
cryptsetup-unlock-mode password
cryptroot-unlock
```

The mode change interrupts a running smartcard lookup or PIN prompt. It also
applies to the remaining disks, so each uses its existing LUKS passphrase
without another smartcard timeout. Use `cryptsetup-unlock-mode status` to see
the selected mode and `cryptsetup-unlock-mode smartcard` to switch back.

## Unlock through a forwarded GnuPG agent

On the workstation, start the GnuPG agent and open a dedicated SSH connection.
The workstation must have the private key or smartcard used for decryption.

```sh
gpg-connect-agent updatestartuptty /bye
ssh -T -o ExitOnForwardFailure=yes \
    -R "127.0.0.1:29418:$(gpgconf --list-dirs agent-extra-socket)" \
    root@server cryptsetup-unlock-mode agent-relay
```

Keep this connection and its standard input open during decryption. Dropbear uses an SSH reverse TCP
forward bound to loopback in the initramfs. The relay provides the root-only
Unix socket `/run/user/0/S.cryptgnupg-agent`. Use the workstation's **extra**
agent socket. Its restricted interface lets the initramfs use the key without
copying private key material to the server.

In a second initramfs SSH session, select the forwarded agent.

```sh
cryptsetup-unlock-mode agent
```

If the SSH server supports Unix socket forwarding directly, the extra agent
socket can be forwarded straight to `/run/user/0/S.cryptgnupg-agent`. Create
the remote directory with mode 0700 before opening the forwarding session.

## Acceptance tests

Run `tests/integration_test.sh` to check a switch during a blocked card probe,
direct password entry for three disks and switching back to smartcard mode.

Run `tests/forwarded_agent_test.sh` with GnuPG and socat installed and TCP
port 29418 free on loopback. It creates a temporary GnuPG key, emulates the SSH
reverse forward and verifies that the keyscript recovers the original binary
key bytes using only the public key on the server side.
