# m5-attest

Ask a Mac's Secure Enclave from another computer: is this the same Mac, and did it start with the same boot policy and the same boot files?

```
export AURORA_ATTESTATION=/path/to/aurora-platform/attestation
./m5-attest enroll user@mac     # once, at a moment when you trust the Mac
./m5-attest check  user@mac     # 0: same, 1: something differs or is missing, 2: no answer
```

The computer sends a random number. The enclave signs it together with the chip's number, the fingerprint of the boot policy and the hashes of the boot files. `check` verifies the signature with the key it saw at `enroll` and names every boot file that changed.

- The Mac needs SSH, `sudo` without a password for this user, and `aurora-attest-collect` from [aurora-platform](https://github.com/aurora-silicon/aurora-platform/tree/main/attestation) in `/usr/local/libexec`.
- After an update of the boot loader, `check` reports the changed files. If the update was yours, enroll again.
- `kernel` in the list of boot files is what the boot loader starts, U-Boot. The Linux kernel comes later and is not measured.
- Trust starts at the first contact, as with SSH. The tool does not check Apple's certificate for the key.
- `~/.config/m5-attest` identifies your Mac. Keep it private.

## Let the answer decide

`m5-attest-gate` lets the Mac open connections to this computer only while its enclave vouches for it, with an nftables table of its own:

- closed from the start of this computer until the first good check;
- shut when something differs, when a part of the answer is missing, or when the Mac stays silent three times in a row although packets come from it. A Mac that is off or asleep keeps its state;
- asked every 15 minutes, and every minute until the answer is good again. A restart of the Mac takes less than three checks, and a Mac that was shut out comes back by itself with the next good answer.

SSH and Tailscale's own port always stay open to the Mac, and so does everything that this computer opens to the Mac. Tailscale's health page and account aren't touched.

Set it up, after `enroll`:

1. Copy `m5-attest` to `/usr/local/bin`, `m5-attest-gate` to `/usr/local/sbin`, the `attestation` folder of aurora-platform to `/usr/local/share/aurora-platform`, and the three units to `/etc/systemd/system`.
2. Copy `m5-attest-gate.conf` to `/etc` and put in all addresses of the Mac: LAN, link-local, and what `tailscale ip` prints there.
3. Run `systemctl edit m5-attest@.service` and set `User=` to the user who enrolled.
4. Run `systemctl enable --now m5-attest-gate.service "m5-attest@$(systemd-escape user@mac).timer"`.

`install-laptop.sh user@mac` does all four. To turn the gate off for good: `sudo systemctl disable --now m5-attest-gate`. `sudo m5-attest-gate status` says whether the Mac is in.

The gate goes by addresses. A changed Mac can take another address on the LAN, but not another one in the Tailscale network.

Tested on a MacBook Pro 14" with M5 Max (J714c): a restart into another Linux kernel keeps the answer the same. Old answers, another enclave key, a changed boot policy and a changed list of boot files are refused.
