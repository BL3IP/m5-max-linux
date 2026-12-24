# sep-pkcs11

Use the Secure Enclave of an Apple silicon Mac as a key store on Linux. `libapple-sep-pkcs11.so` is a PKCS#11 module: OpenSSH, OpenSSL and other programs that know this standard can sign with P-256 keys that the enclave made and never gives out.

You need an Aurora kernel with `/dev/sep-key` and the package `aurora-sep-sk`, which creates the group `sep-key`.

```
sudo dnf install gcc make openssl-devel p11-kit-devel opensc pkcs11-provider
make && sudo make install
sudo usermod -aG sep-key $USER        # then log in again
```

Create a key. The kernel lets only root do this; the module gives the file to whoever owns the folder, so use a folder that you made yourself.

```
M=/usr/local/lib64/libapple-sep-pkcs11.so
mkdir -m 700 ~/.sep-pkcs11
sudo env SEP_PKCS11_DIR=$HOME/.sep-pkcs11 pkcs11-tool --module $M \
    --keypairgen --key-type EC:prime256v1 --usage-sign --id 01 --label laptop
pkcs11-tool --module $M -O                                     # list
pkcs11-tool --module $M --delete-object --type privkey --id 01 # delete the pair
```

**With a PIN.** Add `--login` to the `--keypairgen` command and choose a PIN of 4 to 64 characters. The file is then sealed with it, and programs ask for the PIN before they sign. There is no way to change it: make a new key.

**SSH.** `ssh-keygen -D $M` prints the public key for `authorized_keys`. Then use `ssh -I $M host`, `ssh-add -s $M` (at the prompt: the PIN, or just Enter if there is none), or this line in `~/.ssh/config`:

```
PKCS11Provider /usr/local/lib64/libapple-sep-pkcs11.so
```

**OpenSSL.** Load `pkcs11-provider` with `pkcs11-module-path = /usr/local/lib64/libapple-sep-pkcs11.so` (the configuration file in `test-tools.sh` is complete) and name the key as `pkcs11:token=Secure%20Enclave;id=%01;type=private`, for a certificate request or for a TLS server.

## What protects the key

- The private key exists only inside the enclave. A file in `~/.sep-pkcs11` (or `$SEP_PKCS11_DIR`) holds the name and the record that the enclave wrapped.
- According to the kernel driver, a record works only on the Mac and in the Linux installation that made it. There is no backup: keep a second way in.
- Deleting a key removes the file, and a copy of the file (a snapshot, a backup) still signs on this Mac. To revoke a key, remove its public key from the servers.
- Without a PIN, whoever can read the file on this Mac and open `/dev/sep-key` can sign, but cannot take the key away. For SSH keys that ask for a touch, use `aurora-sep-sk`.
- With a PIN, the file alone does not sign (scrypt and AES-256-GCM). While a program is logged in, the module keeps the PIN in a page of `memfd_secret`: reading the program's memory or looking with a debugger doesn't show it, not even to root. Root can still make the program itself hand it out, with eBPF for example. The program that asks you for the PIN has a copy of its own.

## Limits

- P-256 signatures of a SHA-256 hash only. No encryption, no key exchange, no import.
- About 12 signatures per second on an M5 Max. The driver needs 80 ms for each one, and it does them one after another. Fine for logins, too slow for a busy web server.
- WireGuard and Tailscale cannot use it: their keys are Curve25519, and the enclave makes P-256 keys.

`make check` tests the module with wrong inputs under the address and undefined-behaviour sanitizers, then with `pkcs11-tool`, a private `sshd`, and TLS. It needs `sudo` and the enclave, uses its own folders, and deletes its keys. Tested on a MacBook Pro 14" with M5 Max (J714c), Fedora 45, OpenSSH 10.6, OpenSSL 4.0.
