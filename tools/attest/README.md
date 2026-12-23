# m5-attest

Ask a Mac's Secure Enclave from another computer: is this the same Mac, and did it start with the same boot policy and the same boot files?

```
export AURORA_ATTESTATION=/path/to/aurora-platform/attestation
./m5-attest enroll user@mac     # once, at a moment when you trust the Mac
./m5-attest check  user@mac     # 0: same, 1: something differs, 2: no answer
```

The computer sends a random number. The enclave signs it together with the chip's number, the fingerprint of the boot policy and the hashes of the boot files. `check` verifies the signature with the key it saw at `enroll` and names every boot file that changed.

- The Mac needs SSH, `sudo` without a password for this user, and `aurora-attest-collect` from [aurora-platform](https://github.com/aurora-silicon/aurora-platform/tree/main/attestation) in `/usr/local/libexec`.
- After an update of the boot loader, `check` reports the changed files. If the update was yours, enroll again.
- `kernel` in the list of boot files is what the boot loader starts, U-Boot. The Linux kernel comes later and is not measured.
- Trust starts at the first contact, as with SSH. The tool does not check Apple's certificate for the key.
- `~/.config/m5-attest` identifies your Mac. Keep it private.

For an hourly check, copy `m5-attest` to `~/.local/bin`, the two unit files to `~/.config/systemd/user`, the `attestation` folder to `~/.local/share/aurora-platform/`, and run `systemctl --user enable --now "m5-attest@$(systemd-escape user@mac).timer"`.

Tested on a MacBook Pro 14" with M5 Max (J714c): a restart into another Linux kernel keeps the answer the same. Old answers, another enclave key, a changed boot policy and a changed list of boot files are refused.
