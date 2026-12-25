#!/bin/sh
# Integration tests for local-top, decrypt_gnupg_sc, local-bottom, and hook
# across all Busybox and known initramfs SHELL variants:
# - Default Debian busybox (/usr/bin/busybox sh)
# - dash (/bin/dash)
# - klibc sh (/usr/lib/klibc/bin/sh, used by initramfs-tools when BUSYBOX=n)
# - Ubuntu busybox-initramfs (/usr/lib/initramfs-tools/bin/busybox sh, locally or via Docker)

set -e

fail() {
        echo "FAIL: $1" >&2
        exit 1
}

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT_DIR="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
DECRYPT_SCRIPT="$ROOT_DIR/system-root/lib/cryptsetup/scripts/decrypt_gnupg_sc"
TOP_SCRIPT="$ROOT_DIR/usr/share/initramfs-tools/scripts/local-top/cryptgnupg_sc"
BOTTOM_SCRIPT="$ROOT_DIR/usr/share/initramfs-tools/scripts/local-bottom/cryptgnupg_sc"
HOOK_SCRIPT="$ROOT_DIR/usr/share/initramfs-tools/hooks/cryptgnupg_sc"
MODE_SCRIPT="$ROOT_DIR/sbin/cryptsetup-unlock-mode"

run_suite_with_shell() {
        SUITE_NAME="$1"
        RUN_SHELL="$2"
        STRICT_APPLETS_BIN="${3:-}"

        echo "=================================================="
        echo "Running integration tests with [$SUITE_NAME]: $RUN_SHELL"
        echo "=================================================="

        SANDBOX="$(mktemp -d)"
        MOCK_BIN="$SANDBOX/bin"
        mkdir -p "$MOCK_BIN"
        mkdir -p "$SANDBOX/run"

        cleanup_sandbox() {
                pids=$(pgrep -f "$SANDBOX" 2>/dev/null || true)
                if [ -n "$pids" ]; then
                        kill -9 $pids 2>/dev/null || true
                fi
                rm -rf "$SANDBOX"
        }

        if [ -n "$STRICT_APPLETS_BIN" ]; then
                # Populate PATH exclusively with applets compiled into STRICT_APPLETS_BIN
                # (e.g. Ubuntu busybox-initramfs which lacks head and killall)
                for applet in $("$STRICT_APPLETS_BIN" --list); do
                        ln -sf "$STRICT_APPLETS_BIN" "$MOCK_BIN/$applet"
                done
                TEST_PATH="$MOCK_BIN"
                MOCK_SH="$STRICT_APPLETS_BIN sh"
        else
                TEST_PATH="$MOCK_BIN:$PATH"
                MOCK_SH="/bin/sh"
        fi

        # Mock sleep to keep tests fast while still keeping background daemons alive
        REAL_SLEEP="$(command -v sleep)"
        rm -f "$MOCK_BIN/sleep" "$MOCK_BIN/gpg" "$MOCK_BIN/gpg-connect-agent" "$MOCK_BIN/pcscd" "$MOCK_BIN/gpg-agent" "$MOCK_BIN/plymouth" "$MOCK_BIN/askpass"
        cat <<EOF > "$MOCK_BIN/sleep"
#!$MOCK_SH
case "\$1" in
        100|0.2) exec "$REAL_SLEEP" "\$1" ;;
esac
exit 0
EOF
        chmod +x "$MOCK_BIN/sleep"

        ln -sf "$(command -v setsid)" "$MOCK_BIN/setsid"

        # Mock gpg
        cat <<EOF > "$MOCK_BIN/gpg"
#!$MOCK_SH
printf '%s\n' "\$*" > "$SANDBOX/run/gpg.last_args"
case "\$*" in
        *--list-only*)
                if [ -f "$SANDBOX/multicard_mode" ]; then
                        echo "[GNUPG:] ENC_TO 64D832B7D66CD7E9 1 0" >&2
                else
                        echo "[GNUPG:] ENC_TO 1234567890ABCDEF 1 0" >&2
                fi
                exit 0
                ;;
        *--card-status*)
                if [ -f "$SANDBOX/hold_smartcard" ]; then
                        echo "\$\$" > "$SANDBOX/run/card_probe.pid"
                        exec "$REAL_SLEEP" 100
                fi
                if [ -f "$SANDBOX/gpg_card_status_fail" ]; then
                        exit 1
                fi
                echo "Reader:Yubikey:"
                echo "fpr:0000000000000000000000001111111122222222:0000000000000000000000001234567890ABCDEF:"
                exit 0
                ;;
        *--decrypt*|*-d*)
                if [ -f "$SANDBOX/gpg_decrypt_fail" ]; then
                        exit 1
                fi
                if [ -f "$SANDBOX/multicard_mode" ]; then
                        case "\$*" in
                                *--try-secret-key\ B1A53B265AE53753CCDCED3064D832B7D66CD7E9!*)
                                        ;;
                                *)
                                        echo "wrong key selected: \$*" >&2
                                        exit 1
                                        ;;
                        esac
                fi
                echo "decrypted_key_data"
                exit 0
                ;;
esac
exit 0
EOF
        chmod +x "$MOCK_BIN/gpg"

        # Mock gpg-connect-agent (simulates 2 inserted OpenPGP smartcards where card 1 is wrong and card 2 matches ENC_TO)
        cat <<EOF > "$MOCK_BIN/gpg-connect-agent"
#!$MOCK_SH
if [ ! -f "$SANDBOX/multicard_mode" ]; then
        exit 1
fi
case "\$*" in
        *"SCD DEVINFO"*)
                echo "S SERIALNO D2760001240103030005000070B30000"
                echo "OK"
                echo "S DEVINFO_START"
                echo "S DEVICE zeitcontrol D2760001240103030005000070B30000 openpgp"
                echo "S DEVICE zeitcontrol D276000124010303000500007DBD0000 openpgp"
                echo "S DEVINFO_END"
                echo "OK"
                exit 0
                ;;
        *"SCD SWITCHCARD D2760001240103030005000070B30000"*"SCD LEARN --force"*)
                echo "S READER Yubico YubiKey OTP+FIDO+CCID 01 00"
                echo "S SERIALNO D2760001240103030005000070B30000"
                echo "S KEY-FPR 1 AD28C7633EEB9ACEDCA3D5082351A3C9FD44B05F"
                echo "S KEY-FPR 2 064AEF3D69AF0FDDD9065E6F743C0FE1E5897C03"
                echo "OK"
                exit 0
                ;;
        *"SCD SWITCHCARD D276000124010303000500007DBD0000"*"SCD LEARN --force"*)
                echo "S READER Yubico YubiKey OTP+FIDO+CCID 00 00"
                echo "S SERIALNO D276000124010303000500007DBD0000"
                echo "S KEY-FPR 1 A65020F6C75A8072A05FE61296C0A5DAAC85F25E"
                echo "S KEY-FPR 2 B1A53B265AE53753CCDCED3064D832B7D66CD7E9"
                echo "OK"
                exit 0
                ;;
        *"SCD SWITCHCARD D276000124010303000500007DBD0000"*"LEARN --force"*)
                echo "7DBD" > "$SANDBOX/run/learned_card"
                echo "OK"
                exit 0
                ;;
        *"SCD SWITCHCARD D2760001240103030005000070B30000"*"LEARN --force"*)
                echo "70B3" > "$SANDBOX/run/learned_card"
                echo "OK"
                exit 0
                ;;
esac
exit 0
EOF
        chmod +x "$MOCK_BIN/gpg-connect-agent"

        # Daemon cleanup must never match processes outside this fixture.
        rm -f "$MOCK_BIN/pidof"
        cat <<EOF > "$MOCK_BIN/pidof"
#!$MOCK_SH
[ "\$1" = pcscd ] || exit 1
[ -r "$SANDBOX/run/mock-pcscd.pid" ] || exit 1
read -r pid < "$SANDBOX/run/mock-pcscd.pid"
kill -0 "\$pid" 2>/dev/null || exit 1
printf '%s\n' "\$pid"
EOF
        chmod +x "$MOCK_BIN/pidof"

        # Mock pcscd (records args so --disable-polkit can be verified; keeps argv via shell process)
        cat <<EOF > "$MOCK_BIN/pcscd"
#!$MOCK_SH
if [ "\$1" = "--help" ]; then
        echo "  --disable-polkit"
        exit 0
fi
printf '%s\n' "\$*" > "$SANDBOX/run/pcscd.args"
printf '%s\n' "\$\$" > "$SANDBOX/run/mock-pcscd.pid"
"$REAL_SLEEP" 100
EOF
        chmod +x "$MOCK_BIN/pcscd"

        # Mock gpg-agent
        cat <<EOF > "$MOCK_BIN/gpg-agent"
#!$MOCK_SH
pid_file=""
while [ "\$#" -gt 0 ]; do
        case "\$1" in
                --pid-file)
                        pid_file="\$2"
                        shift 2
                        ;;
                *)
                        shift
                        ;;
        esac
done

if [ -n "\$pid_file" ]; then
        "$REAL_SLEEP" 100 &
        echo \$! > "\$pid_file"
fi
exit 0
EOF
        chmod +x "$MOCK_BIN/gpg-agent"

        # Mock plymouth
        cat <<EOF > "$MOCK_BIN/plymouth"
#!$MOCK_SH
exit 0
EOF
        chmod +x "$MOCK_BIN/plymouth"

        # Mock askpass
        cat <<EOF > "$MOCK_BIN/askpass"
#!$MOCK_SH
case "\$1" in
        "Please unlock disk "*) printf '%s' "password-for-\$CRYPTTAB_NAME" ;;
        *) printf '%s' mock_pin ;;
esac
EOF
        chmod +x "$MOCK_BIN/askpass"

        export CRYPTSETUP_RUN_DIR="$SANDBOX/run"
        export CRYPTSETUP_ASKPASS="$MOCK_BIN/askpass"
        export CRYPTSETUP_DECRYPT_SCRIPT="$DECRYPT_SCRIPT"
        export GNUPGHOME="$SANDBOX/gnupg"
        mkdir -p "$GNUPGHOME"

        # -----------------
        # Test 0: local-top starts pcscd with --disable-polkit and replaces any non-polkit-disabled pcscd
        # -----------------
        echo "[$SUITE_NAME] Test 0: local-top starts pcscd with --disable-polkit..."
        PATH="$TEST_PATH" "$MOCK_BIN/pcscd" --foreground >/dev/null 2>&1 &
        ROGUE_PID=$!
        echo "$ROGUE_PID" > "$SANDBOX/run/pcscd.pid"
        "$REAL_SLEEP" 0.1

        PATH="$TEST_PATH" $RUN_SHELL "$TOP_SCRIPT" || {
                cleanup_sandbox
                fail "[$SUITE_NAME] local-top script failed"
        }
        "$REAL_SLEEP" 0.1

        [ -f "$SANDBOX/run/pcscd.pid" ] || { cleanup_sandbox; fail "[$SUITE_NAME] local-top did not create pcscd.pid"; }
        TOP_P_PID=$(cat "$SANDBOX/run/pcscd.pid")
        [ "$TOP_P_PID" != "$ROGUE_PID" ] || { cleanup_sandbox; fail "[$SUITE_NAME] local-top kept pcscd running without --disable-polkit"; }
        kill -0 "$TOP_P_PID" 2>/dev/null || { cleanup_sandbox; fail "[$SUITE_NAME] local-top pcscd is not running"; }
        case "$(cat "$SANDBOX/run/pcscd.args" 2>/dev/null)" in
                *--disable-polkit*) ;;
                *) cleanup_sandbox; fail "[$SUITE_NAME] pcscd was not started with --disable-polkit" ;;
        esac

        # -----------------
        # Test 1: Successful decryption reuses local-top pcscd and preserves daemons (deferred to local-bottom)
        # -----------------
        echo "[$SUITE_NAME] Test 1: Successful decryption reuses local-top pcscd and preserves daemons..."
        OUT="$(PATH="$TEST_PATH" $RUN_SHELL "$DECRYPT_SCRIPT" "$SANDBOX/key.gpg")" || {
                cleanup_sandbox
                fail "[$SUITE_NAME] decryption script failed"
        }
        [ "$OUT" = "decrypted_key_data" ] || {
                cleanup_sandbox
                fail "[$SUITE_NAME] unexpected decrypted output: $OUT"
        }

        [ -f "$SANDBOX/run/pcscd.pid" ] || { cleanup_sandbox; fail "[$SUITE_NAME] pcscd.pid was not created"; }
        [ -f "$SANDBOX/run/gpg-agent.pid" ] || { cleanup_sandbox; fail "[$SUITE_NAME] gpg-agent.pid was not created"; }

        P_PID=$(cat "$SANDBOX/run/pcscd.pid")
        A_PID=$(cat "$SANDBOX/run/gpg-agent.pid")

        [ "$P_PID" = "$TOP_P_PID" ] || { cleanup_sandbox; fail "[$SUITE_NAME] decrypt_gnupg_sc restarted already valid local-top pcscd"; }
        kill -0 "$P_PID" 2>/dev/null || { cleanup_sandbox; fail "[$SUITE_NAME] pcscd was not kept running"; }
        kill -0 "$A_PID" 2>/dev/null || { cleanup_sandbox; fail "[$SUITE_NAME] gpg-agent was not kept running"; }

        # -----------------
        # Test 2: Local bottom script terminates the daemons
        # -----------------
        echo "[$SUITE_NAME] Test 2: Local bottom script termination..."
        PATH="$TEST_PATH" $RUN_SHELL "$BOTTOM_SCRIPT" || {
                cleanup_sandbox
                fail "[$SUITE_NAME] local-bottom script failed"
        }

        [ ! -f "$SANDBOX/run/pcscd.pid" ] || { cleanup_sandbox; fail "[$SUITE_NAME] pcscd.pid was not cleaned up"; }
        [ ! -f "$SANDBOX/run/gpg-agent.pid" ] || { cleanup_sandbox; fail "[$SUITE_NAME] gpg-agent.pid was not cleaned up"; }

        "$REAL_SLEEP" 0.2
        if kill -0 "$P_PID" 2>/dev/null; then
                cleanup_sandbox
                fail "[$SUITE_NAME] pcscd process was not terminated"
        fi
        if kill -0 "$A_PID" 2>/dev/null; then
                cleanup_sandbox
                fail "[$SUITE_NAME] gpg-agent process was not terminated"
        fi

        # -----------------
        # Test 3: Decryption failure terminates daemons immediately
        # -----------------
        echo "[$SUITE_NAME] Test 3: Decryption failure terminates daemons immediately..."
        touch "$SANDBOX/gpg_decrypt_fail"

        if PATH="$TEST_PATH" $RUN_SHELL "$DECRYPT_SCRIPT" "$SANDBOX/key.gpg" 2>/dev/null; then
                cleanup_sandbox
                fail "[$SUITE_NAME] decryption script unexpectedly succeeded on failure test"
        fi

        [ ! -f "$SANDBOX/run/pcscd.pid" ] || { cleanup_sandbox; fail "[$SUITE_NAME] pcscd.pid was not cleaned up on failure"; }
        [ ! -f "$SANDBOX/run/gpg-agent.pid" ] || { cleanup_sandbox; fail "[$SUITE_NAME] gpg-agent.pid was not cleaned up on failure"; }

        rm -f "$SANDBOX/gpg_decrypt_fail"

        # -----------------
        # Test 4: Multi-card selection skips non-matching card 1 and selects/learns matching card 2
        # -----------------
        echo "[$SUITE_NAME] Test 4: Multi-card selection picks card matching ENC_TO..."
        touch "$SANDBOX/multicard_mode"
        OUT="$(PATH="$TEST_PATH" $RUN_SHELL "$DECRYPT_SCRIPT" "$SANDBOX/key.gpg")" || {
                cleanup_sandbox
                fail "[$SUITE_NAME] multi-card decryption script failed"
        }
        [ "$OUT" = "decrypted_key_data" ] || {
                cleanup_sandbox
                fail "[$SUITE_NAME] unexpected multi-card decrypted output: $OUT"
        }
        [ "$(cat "$SANDBOX/run/learned_card" 2>/dev/null)" = "7DBD" ] || {
                cleanup_sandbox
                fail "[$SUITE_NAME] did not run agent LEARN --force on matching second card"
        }
        rm -f "$SANDBOX/multicard_mode"

        # Test 5: An in-flight card probe is cancelled and later disks use
        # their LUKS passphrase immediately instead of repeating card detection.
        echo "[$SUITE_NAME] Test 5: switch to LUKS passphrases during a blocked card probe..."
        touch "$SANDBOX/hold_smartcard"
        PATH="$TEST_PATH" CRYPTTAB_NAME=ubuntu_crypt $RUN_SHELL "$DECRYPT_SCRIPT" "$SANDBOX/key.gpg" > "$SANDBOX/first.out" &
        UNLOCK_PID=$!
        tries=0
        while [ ! -s "$SANDBOX/run/card_probe.pid" ] && [ "$tries" -lt 50 ]; do
                "$REAL_SLEEP" 0.1
                tries=$((tries + 1))
        done
        [ -s "$SANDBOX/run/card_probe.pid" ] || { cleanup_sandbox; fail "[$SUITE_NAME] card probe never started"; }
        PATH="$TEST_PATH" $RUN_SHELL "$MODE_SCRIPT" password
        tries=0
        while kill -0 "$UNLOCK_PID" 2>/dev/null && [ "$tries" -lt 30 ]; do
                "$REAL_SLEEP" 0.1
                tries=$((tries + 1))
        done
        if kill -0 "$UNLOCK_PID" 2>/dev/null; then
                kill "$UNLOCK_PID" 2>/dev/null || true
                cleanup_sandbox
                fail "[$SUITE_NAME] unlock stayed blocked on the card probe"
        fi
        wait "$UNLOCK_PID" || { cleanup_sandbox; fail "[$SUITE_NAME] switched unlock failed"; }
        [ "$(cat "$SANDBOX/first.out")" = password-for-ubuntu_crypt ] || { cleanup_sandbox; fail "[$SUITE_NAME] wrong first disk password"; }
        rm "$SANDBOX/run/card_probe.pid"
        for disk in md0_crypt home_crypt; do
                OUT="$(PATH="$TEST_PATH" CRYPTTAB_NAME="$disk" $RUN_SHELL "$DECRYPT_SCRIPT" "$SANDBOX/key.gpg")" ||
                        { cleanup_sandbox; fail "[$SUITE_NAME] password unlock failed for $disk"; }
                [ "$OUT" = "password-for-$disk" ] || { cleanup_sandbox; fail "[$SUITE_NAME] wrong password for $disk"; }
        done
        [ ! -e "$SANDBOX/run/card_probe.pid" ] || { cleanup_sandbox; fail "[$SUITE_NAME] password mode probed a card"; }
        rm "$SANDBOX/hold_smartcard"
        PATH="$TEST_PATH" $RUN_SHELL "$MODE_SCRIPT" smartcard
        OUT="$(PATH="$TEST_PATH" $RUN_SHELL "$DECRYPT_SCRIPT" "$SANDBOX/key.gpg")" ||
                { cleanup_sandbox; fail "[$SUITE_NAME] could not restore smartcard mode"; }
        [ "$OUT" = decrypted_key_data ] || { cleanup_sandbox; fail "[$SUITE_NAME] wrong output after restoring smartcard mode"; }

        cleanup_sandbox
        echo "[$SUITE_NAME] Passed!"
}

run_hook_disable_cryptopensc_test() {
        echo "=================================================="
        echo "Running hook cryptopensc disablement test..."
        echo "=================================================="
        HOOK_SANDBOX="$(mktemp -d)"
        mkdir -p "$HOOK_SANDBOX/destdir/lib/cryptsetup/scripts" \
                 "$HOOK_SANDBOX/destdir/scripts/local-top" \
                 "$HOOK_SANDBOX/destdir/scripts/local-bottom" \
                 "$HOOK_SANDBOX/destdir/conf/conf.d" \
                 "$HOOK_SANDBOX/usr/share/initramfs-tools"

        cat <<'MOCK_HF' > "$HOOK_SANDBOX/usr/share/initramfs-tools/hook-functions"
copy_exec() { :; }
MOCK_HF

        touch "$HOOK_SANDBOX/destdir/lib/cryptsetup/scripts/decrypt_gnupg_sc"
        chmod +x "$HOOK_SANDBOX/destdir/lib/cryptsetup/scripts/decrypt_gnupg_sc"
        touch "$HOOK_SANDBOX/destdir/scripts/local-top/cryptopensc"
        touch "$HOOK_SANDBOX/destdir/scripts/local-bottom/cryptopensc"
        echo "target=md1_crypt,source=UUID=0000,key=none" > "$HOOK_SANDBOX/destdir/conf/conf.d/cryptroot"

        # Run a patched view of the hook using the mock hook-functions in the sandbox
        sed "s|/usr/share/initramfs-tools/hook-functions|$HOOK_SANDBOX/usr/share/initramfs-tools/hook-functions|" "$HOOK_SCRIPT" > "$HOOK_SANDBOX/hook_under_test"
        chmod +x "$HOOK_SANDBOX/hook_under_test"

        DESTDIR="$HOOK_SANDBOX/destdir" /bin/sh "$HOOK_SANDBOX/hook_under_test" || {
                rm -rf "$HOOK_SANDBOX"
                fail "cryptgnupg_sc hook execution failed"
        }

        if [ -e "$HOOK_SANDBOX/destdir/scripts/local-top/cryptopensc" ] || [ -e "$HOOK_SANDBOX/destdir/scripts/local-bottom/cryptopensc" ]; then
                rm -rf "$HOOK_SANDBOX"
                fail "cryptgnupg_sc hook did not remove Debian cryptopensc boot scripts"
        fi

        rm -rf "$HOOK_SANDBOX"
        echo "[hook-disable-cryptopensc] Passed!"
}

run_ubuntu_docker_tests() {
        DOCKER_CMD=""
        if docker info >/dev/null 2>&1; then
                DOCKER_CMD="docker"
        elif command -v sg >/dev/null 2>&1 && sg docker -c "docker info" >/dev/null 2>&1; then
                DOCKER_CMD="sg docker -c"
        else
                return 1
        fi

        echo "=================================================="
        echo "Running Ubuntu busybox-initramfs & dash tests in Docker (ubuntu:24.04)..."
        echo "=================================================="

        INNER_CMD='set -e
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq busybox-initramfs busybox-static dash klibc-utils procps >/dev/null
/workspace/tests/integration_test.sh --local-only'

        if [ "$DOCKER_CMD" = "docker" ]; then
                docker run --rm -v "$ROOT_DIR:/workspace:ro" ubuntu:24.04 /bin/sh -c "$INNER_CMD"
        else
                sg docker -c "docker run --rm -v '$ROOT_DIR:/workspace:ro' ubuntu:24.04 /bin/sh -c '$INNER_CMD'"
        fi
}

UBUNTU_BUSYBOX_BIN=${UBUNTU_BUSYBOX_BIN:-/usr/lib/initramfs-tools/bin/busybox}
LOCAL_ONLY=0
if [ "${1:-}" = "--local-only" ]; then
        LOCAL_ONLY=1
fi

run_hook_disable_cryptopensc_test

RAN_ANY=0

# 1. Ubuntu busybox-initramfs (strictly restricted to its compiled-in applets!)
if [ -x "$UBUNTU_BUSYBOX_BIN" ]; then
        run_suite_with_shell "ubuntu-busybox-initramfs" "$UBUNTU_BUSYBOX_BIN sh" "$UBUNTU_BUSYBOX_BIN"
        RAN_ANY=1
fi

# 2. Default Debian / system busybox
if [ -x /usr/bin/busybox ]; then
        run_suite_with_shell "debian-busybox" "/usr/bin/busybox sh"
        RAN_ANY=1
elif command -v busybox >/dev/null 2>&1; then
        run_suite_with_shell "busybox" "busybox sh"
        RAN_ANY=1
fi

# 3. dash
if [ -x /bin/dash ]; then
        run_suite_with_shell "dash" "/bin/dash"
        RAN_ANY=1
elif command -v dash >/dev/null 2>&1; then
        run_suite_with_shell "dash" "dash"
        RAN_ANY=1
fi

# 4. klibc sh (used by initramfs-tools when BUSYBOX=n)
if [ -x /usr/lib/klibc/bin/sh ]; then
        run_suite_with_shell "klibc-sh" "/usr/lib/klibc/bin/sh"
        RAN_ANY=1
fi

# 5. Fallback /bin/sh if nothing else matched
if [ "$RAN_ANY" -eq 0 ]; then
        run_suite_with_shell "sh" "/bin/sh"
fi

# 6. If Ubuntu busybox-initramfs is not installed locally and not running inside container, test it via Docker
if [ "$LOCAL_ONLY" -eq 0 ] && [ ! -x "$UBUNTU_BUSYBOX_BIN" ]; then
        if command -v docker >/dev/null 2>&1; then
                run_ubuntu_docker_tests || fail "Ubuntu Docker integration test failed"
        else
                echo "SKIP: /usr/lib/initramfs-tools/bin/busybox and docker not found" >&2
        fi
fi

echo "All shell variant integration tests passed successfully!"
exit 0
