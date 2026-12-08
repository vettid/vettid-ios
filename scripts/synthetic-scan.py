#!/usr/bin/env python3
"""The synthetic release log material scan of scripts/release-check.sh (IOS-PLAN §4.22).

  synthetic-scan.py <synthetic dir> <VettID.app>   fail when the app holds any of it
  synthetic-scan.py <synthetic dir> --patterns     print each pattern's name and length

The patterns are derived here, when the check runs, from the TEST-ONLY files of the release log vectors' synthetic/
directory (VettIDAttestation's test resources, which no app target bundles): the synthetic TrustedRoot's bytes, and each
synthetic public key (every tlog key of the root and every manifest key of config.json) as raw bytes (the 65-byte
uncompressed point and its 64-byte X || Y form), SubjectPublicKeyInfo DER, base64 (standard and URL-safe, of each of
those three forms) and hex (lower and upper case, of each form). Every file of the app is read as bytes, whole, so a key
compiled into a binary's data is found as well as one in a text. This scan is a backstop; the real control is the
positive pins (VettIDAttestation's ReleaseLogPinned).
"""
import base64
import json
import os
import sys

# The DER prefix of a P-256 SubjectPublicKeyInfo (id-ecPublicKey, prime256v1, BIT STRING of 66 bytes).
P256_SPKI_PREFIX = bytes.fromhex("3059301306072a8648ce3d020106082a8648ce3d030107034200")


def spki_point(spki_b64, where):
    der = base64.b64decode(spki_b64, validate=True)
    if len(der) != 91 or not der.startswith(P256_SPKI_PREFIX) or der[26] != 0x04:
        sys.exit(f"synthetic-scan: {where} is not a P-256 SubjectPublicKeyInfo")
    return der, der[26:]


def patterns(synthetic_dir):
    """[(name, bytes)]: everything the app must not hold."""
    with open(os.path.join(synthetic_dir, "config.json"), "rb") as f:
        config = json.load(f)
    root_path = os.path.join(synthetic_dir, config["trusted_root"])
    with open(root_path, "rb") as f:
        root_bytes = f.read()
    root = json.loads(root_bytes)

    keys = []
    for i, tlog in enumerate(root["tlogs"]):
        keys.append((f"tlog key {i} ({tlog['baseUrl']})", tlog["publicKey"]["rawBytes"]))
    for k in config["manifest_keys"]:
        keys.append((f"manifest key {k['key_id']}", k["spki"]))
    # A synthetic directory without its keys would make the scan prove nothing.
    if len(root["tlogs"]) == 0 or len(config["manifest_keys"]) == 0:
        sys.exit("synthetic-scan: the synthetic directory names no tlog key or no manifest key")

    out = [("the synthetic TrustedRoot's bytes", root_bytes),
           ("the synthetic TrustedRoot's bytes, trimmed", root_bytes.strip()),
           ("the synthetic TrustedRoot, compact JSON", json.dumps(root, separators=(",", ":")).encode())]
    for name, spki_b64 in keys:
        der, point = spki_point(spki_b64, name)
        forms = [("raw (uncompressed point)", point), ("raw (X || Y)", point[1:]), ("SPKI DER", der)]
        for form, data in forms:
            out.append((f"{name}: {form}", data))
            out.append((f"{name}: {form}, base64", base64.b64encode(data)))
            out.append((f"{name}: {form}, base64url", base64.urlsafe_b64encode(data).rstrip(b"=")))
            out.append((f"{name}: {form}, hex", data.hex().encode()))
            out.append((f"{name}: {form}, HEX", data.hex().upper().encode()))
    return out


def scan(synthetic_dir, app):
    pats = patterns(synthetic_dir)
    found = []
    files = 0
    for dirpath, _, names in os.walk(app):
        for n in names:
            path = os.path.join(dirpath, n)
            if os.path.islink(path):
                continue
            with open(path, "rb") as f:
                data = f.read()
            files += 1
            for name, pat in pats:
                if pat in data:
                    found.append(f"{os.path.relpath(path, app)}: {name}")
    if files == 0:
        sys.exit(f"synthetic-scan: no files under {app}")
    if found:
        for line in found:
            print(f"{app}: synthetic release log material: {line}", file=sys.stderr)
        sys.exit(1)
    print(f"{app}: {len(pats)} synthetic release log patterns absent from {files} files")


def main():
    if len(sys.argv) != 3:
        sys.exit("usage: synthetic-scan.py <synthetic dir> (<VettID.app> | --patterns)")
    synthetic_dir, target = sys.argv[1], sys.argv[2]
    if target == "--patterns":
        for name, pat in patterns(synthetic_dir):
            print(f"{len(pat)}\t{name}")
        return
    if not os.path.isdir(target):
        sys.exit(f"synthetic-scan: no app at {target}")
    scan(synthetic_dir, target)


if __name__ == "__main__":
    main()
