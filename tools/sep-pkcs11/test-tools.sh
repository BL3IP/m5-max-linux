#!/bin/bash
# SPDX-License-Identifier: MIT
# test-tools.sh MODULE: pkcs11-tool, OpenSSH and OpenSSL sign with a key in the enclave.
# Run it as a user of the group sep-key who may use sudo (only root may create keys).
# Uses its own folder, keys, configuration files and ports on 127.0.0.1.
set -u
module=$(realpath "$1")
T=$(mktemp -d)
port=$((20000 + RANDOM % 20000))
uri='pkcs11:token=Secure%20Enclave;id=%01'
failed=0
cd "$T" || exit 2
export SEP_PKCS11_DIR=$T/keys

cleanup() {
	kill $(jobs -p) 2>/dev/null
	rm -rf "$T"
}
trap cleanup EXIT

title() { printf '\n== %s\n' "$*"; }
show() { printf '$ %s\n' "$*" | sed "s#$T/##g; s#$module#MODULE#g"; "$@" 2>&1 | sed "s#$T/##g"; return "${PIPESTATUS[0]}"; }
must() { show "$@" || { echo "FAIL: $*"; failed=1; }; }
must_fail() { if show "$@"; then echo "FAIL: this had to be refused"; failed=1; else echo "(refused, as it must be)"; fi; }
p11() { must pkcs11-tool --module "$module" "$@"; }
wait_port() { for _ in $(seq 50); do (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null && return; sleep 0.1; done; echo "FAIL: no server"; failed=1; }

title "create two keys"
mkdir -m 700 keys
for id in 01 02; do
	must sudo env SEP_PKCS11_DIR="$SEP_PKCS11_DIR" pkcs11-tool --module "$module" \
		--keypairgen --key-type EC:prime256v1 --usage-sign --id $id --label "test $id"
done
must stat -c '%A %n' keys/01 keys/02
must test -O keys/01	# root made it, and it belongs to this user
must_fail sudo env SEP_PKCS11_DIR="$SEP_PKCS11_DIR" pkcs11-tool --module "$module" \
	--keypairgen --key-type EC:secp384r1 --usage-sign --id 03

title "pkcs11-tool"
p11 -L
p11 -M
p11 -O
echo "a message" >msg
openssl dgst -sha256 -binary msg >digest
p11 --sign -m ECDSA --id 01 -i digest -o sig --signature-format openssl
p11 --read-object --type pubkey --id 01 -o pub.der
must openssl dgst -sha256 -verify pub.der -keyform DER -signature sig msg
echo "another message" >msg2
must_fail openssl dgst -sha256 -verify pub.der -keyform DER -signature sig msg2
p11 --test

title "OpenSSH"
ssh-keygen -q -t ed25519 -N '' -f hostkey
cat >sshd_config <<END
Port $port
ListenAddress 127.0.0.1
HostKey $T/hostkey
PidFile none
AuthorizedKeysFile $T/authorized_keys
StrictModes no
UsePAM no
PasswordAuthentication no
KbdInteractiveAuthentication no
LogLevel VERBOSE
END
cat >ssh_config <<END
Host test
	HostName 127.0.0.1
	Port $port
	UserKnownHostsFile $T/known_hosts
	StrictHostKeyChecking accept-new
	IdentityAgent none
	BatchMode yes
	LogLevel ERROR
Host test-config
	HostName 127.0.0.1
	Port $port
	UserKnownHostsFile $T/known_hosts
	StrictHostKeyChecking accept-new
	IdentityAgent none
	BatchMode yes
	LogLevel ERROR
	PKCS11Provider $module
END
ssh-keygen -D "$module" | grep 'test 01' >authorized_keys
must cut -d' ' -f1,3- authorized_keys
/usr/sbin/sshd -D -e -f sshd_config 2>sshd.log &
wait_port $port
must ssh -F ssh_config -I "$module" test echo "logged in with ssh -I"
must ssh -F ssh_config test-config echo "logged in with PKCS11Provider"
must_fail ssh -F ssh_config test echo "logged in without the module"
ssh-keygen -D "$module" | grep 'test 02' >authorized_keys
must ssh -F ssh_config test-config echo "logged in with the second key"
SEP_PKCS11_DIR=$T/empty must_fail ssh -F ssh_config test-config echo "logged in without a key"
export module T
must ssh-agent -P "$module" sh -c 'echo | ssh-add -q -s "$module" && ssh-add -l | cut -d" " -f1,3- &&
	ssh -F ssh_config -o IdentityAgent="$SSH_AUTH_SOCK" test echo "logged in with the second key through ssh-agent"'
show grep -o 'Accepted publickey.*ssh2: [A-Z0-9-]*' sshd.log | sed 's/for .* port [0-9]*/.../'

title "OpenSSL"
cat >openssl.cnf <<END
openssl_conf = init
[init]
providers = providers
[providers]
default = default_provider
pkcs11 = pkcs11_provider
[default_provider]
activate = 1
[pkcs11_provider]
pkcs11-module-path = $module
activate = 1
[req]
distinguished_name = name
[name]
END
export OPENSSL_CONF=$T/openssl.cnf
must openssl req -new -sha256 -key "$uri;type=private" -subj /CN=localhost -out req.pem
must openssl req -in req.pem -verify -noout -text
must openssl req -x509 -days 1 -sha256 -key "$uri;type=private" -subj /CN=localhost \
	-addext subjectAltName=DNS:localhost -out cert.pem
must_fail openssl pkey -in "$uri;type=private" -out private.pem	# there is nothing to export
must_fail grep "PRIVATE KEY" private.pem
openssl s_server -accept 127.0.0.1:$((port + 1)) -cert cert.pem -key "$uri;type=private" -www >server.log 2>&1 &
wait_port $((port + 1))
for version in tls1_3 tls1_2; do
	must env -u OPENSSL_CONF openssl s_client -connect 127.0.0.1:$((port + 1)) -$version -servername localhost \
		-verify_hostname localhost -verify_return_error -CAfile cert.pem -brief </dev/null
done
unset OPENSSL_CONF

title "delete the keys"
must_fail pkcs11-tool --module "$module" --delete-object --type pubkey --id 01
p11 --delete-object --type privkey --id 01
p11 --delete-object --type privkey --id 02
p11 -O
must rmdir keys

title "$([ $failed = 0 ] && echo "all steps passed" || echo "SOME STEPS FAILED")"
exit $failed
