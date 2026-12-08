# Test fixtures (copied or generated, do not edit)

All public, TEST-ONLY data. A fixture that no longer verifies is a stop-and-report item, never a skip.

- `nitro/aws-attestation-2025-09-16.b64`: copied verbatim from vettid-vault `vms/nitro/testdata/` (commit
  7f2c5b7bd8c6c04b6f46df610a6aa1f4d29104fe), the same file vettid-android checks. A real AWS Nitro Enclaves attestation
  document (base64) from an enclave in us-east-1 on 2025-09-16, originally from the test fixtures of tkhq/rust-sdk
  (Apache-2.0). It shows the NSM's actual encoding: an untagged COSE_Sign1 whose payload is an indefinite-length CBOR
  map, with `nonce` null.
- `nitro/staging-enclave-2026-10-18.json`: one staging `GET /api/vault/enclave` answer (MEMBER-API "Vault (alternate
  channel)": `instance_id`, `release`, `descriptor`, `attestation`, unchanged), staging release 15, fetched
  2026-10-18T00:50:36Z from the staging instance registry the route reads, as posted in issue #49. Public data.
- `nitro/test-pki.json`: written by `scripts/nitro-test-pki`: a P-384 root, intermediate and leaf shaped like AWS
  Nitro's, from the public scalars 48 × 0x31, 0x32 and 0x33. The tests sign fake NSM documents with the leaf key.
- `manifest/staging-pcr-manifest-serial1.json` and `manifest/staging-pcr-manifest-serial17.json`: the documents
  `https://staging.vettid.org/.well-known/vettid/pcr-manifest.json` served, copied verbatim from vettid.org
  `vault/staging/pcr-manifest.json` at commits 3b2532372570ce82b947e927e59619e78340306b (serial 1, the copy
  vettid-android checks) and 8f5c03a301614d5608d68221b9334aaeb799a2ea (serial 17, 2026-10-16), signed by the staging
  channel's key A (`key_id` e9b3a403423120ac).
- `releaselog/rekor-entry-4287527259.json`: one entry of Sigstore's public Rekor v1 log (`rekor.sigstore.dev`), a
  `dsse` 0.0.1 entry by another publisher (its verifier is a certificate), fetched 2026-12-07 with
  `GET https://rekor.sigstore.dev/api/v1/log/entries?logIndex=4287527259`, unchanged. Public data. It checks the log
  half of the release log check against real bytes: the leaf hash, the RFC 9162 inclusion proof, the checkpoint and
  the signed entry timestamp. It is not one of the release log vectors, which come from vettid.org
  `testdata/release-log/` (VAULT-MESSAGING §11.10.1).
- `releaselog/sigstore-trusted-root.json`: Sigstore's public TrustedRoot, `targets/trusted_root.json` of
  `sigstore/root-signing` on `main`, fetched 2026-12-07, unchanged. Public data.
- `releaselog-vectors/`: the release log check's vectors, copied unchanged from vettid.org `testdata/release-log/`
  (commit d663ca33ee635f58db9ca36b6821f9407ed24d41, VAULT-MESSAGING §11.10.1, IOS-PLAN §7): every file of `mutation/`
  (the vectors and `expected.json`) and `synthetic/config.json` and `synthetic/trusted_root.json`, the TEST-ONLY
  synthetic setting the tests load in place of the pinned values. Every vector is mutation-only, signed under
  TEST-ONLY synthetic keys; the synthetic root and keys are never in a shipped build. The private keys of
  `synthetic/keys/` are not copied. A vector that fails is a stop-and-report item, never edited or skipped.
- `vectors/release.json`: the VAULT-MESSAGING §16 vector from vettid-vault `testdata/vectors/`, the same file as
  `Packages/VettIDCrypto/Tests/VettIDCryptoTests/Resources/vectors/release.json` (see its SOURCE.md).

`sha256sum`:

```
5f9d15f36e5fec19e6798b22d86d8b84f822a3a77b859bf9453f4e3f85c33b21  nitro/aws-attestation-2025-09-16.b64
76538e4fa0f6ff8b019931cd6ee43ebd6874f9f9f775440356e22dc3299a02f4  nitro/staging-enclave-2026-10-18.json
3ead842d1471a0c49ea4bd860585aaa2b53b6f1235ceb0adaadd89a9ebb83554  nitro/test-pki.json
ccdb2c9bd255363b9a0d0166f46ada4659e7f2373f8f4fc66ecc864e3a5a6b38  manifest/staging-pcr-manifest-serial1.json
e010990d9f64ab736cd3884cd0c1ecb28b08a9fa9cea71401d9603e823dd2479  manifest/staging-pcr-manifest-serial17.json
d289d00b1ebda9183dfcdebd7490fc921cb01234fd1ce52a24a2d451ba03258f  releaselog/rekor-entry-4287527259.json
6494e21ea73fa7ee769f85f57d5a3e6a08725eae1e38c755fc3517c9e6bc0b66  releaselog/sigstore-trusted-root.json
9018451e885b74270e5b336603bbb9820e20e90d23be06488f34b5ba44be51d5  releaselog-vectors/mutation/checkpoint-extra-lines.json
187e48c4fa1d7eb3ff03c51b561c159d8fa76e4f76928bec8fb79768d7e140f2  releaselog-vectors/mutation/checkpoint-origin-host-prefix.json
ebb77c362578c9d17b7b5f717e8702ec112efa8d118c48dd4d5338973e45ab77  releaselog-vectors/mutation/checkpoint-origin-no-tree-id.json
f1493d1e13799cabe1ec0c1e6b34ad2d4afa15ac3e38efffc0bffba4459fcaec  releaselog-vectors/mutation/checkpoint-origin-tree-id-not-decimal.json
49256297d883e5d240a9ce03c93f104f8804b47d377c17350122af8e3f0a1509  releaselog-vectors/mutation/checkpoint-other-origin.json
4bf24ff152caf4ac2dffac4db11d0ebcb508840b776f0788c3180912e0503e93  releaselog-vectors/mutation/checkpoint-size-not-decimal.json
be0254e2ae609c60b3fdd22b3c087b04840d442aed23420af9b781d66a726e84  releaselog-vectors/mutation/checkpoint-two-signatures.json
28ead92265b6287175ef7d5fd75d9b145446e482c5853210ac43fd8012496cba  releaselog-vectors/mutation/checkpoint-unpinned-key.json
8981cd796b7d18d0209aec3f47581b5553ea53161309f261a346992976689c67  releaselog-vectors/mutation/entry-api-version.json
45e9f9c3165aa79d62f34b8547dee509e724197b45ddd3a1bbf7704bcf2e9ad6  releaselog-vectors/mutation/entry-other-host.json
db6c0614fdfea3a679a29b72b3cef2cf286456e46c0143af472720bd0481fce2  releaselog-vectors/mutation/envelope-keyid-and-hint.json
f0a1e2bdee79bcf070d90dd4f9bd8e600b4df55db60c702cbd2316584c3722a0  releaselog-vectors/mutation/envelope-other-payload-type.json
fb56f857d903b0f05b6c5b12f21f3f1d07e808a562f7d99ad0ced4ef18edce17  releaselog-vectors/mutation/expected.json
8bcab87bcd02a634f7515898bb34788abf7e022c7c6d5ef1cd4391491b3c9ce1  releaselog-vectors/mutation/log-key-expired.json
f2543ab3a8add6a97ff13c67948b7b244b1265d69716b64ab764351184ea7f04  releaselog-vectors/mutation/log-signatures-high-s.json
d522933e4cddaf4a899c08c2cd75a7dc1bb2b25298e91d66714f1b178dac3ad0  releaselog-vectors/mutation/positive.json
fe0d6498f8ee443e4d8339ca8bd26f1018b3d3fdc7251c1fb218cb2dcd6b294f  releaselog-vectors/mutation/proof-other-root.json
623c222d7c4f1f855230bbbb6790bfc1b750fd2c2533f4a237f9e2da2b8115e1  releaselog-vectors/mutation/proof-other-size.json
45668a276b372e2647d710a2e5a2f626e7997b80bfa297f6affe008279588416  releaselog-vectors/mutation/set-other-body.json
1199f541dda18e4a7513d0bf28d803e8842328da8800828854cbe9c91a2219e7  releaselog-vectors/mutation/set-other-integrated-time.json
99b4e8211294f5e65589d460f6d3fe0ea61a6f5c287376f2ccf1706631e20489  releaselog-vectors/mutation/set-other-log-id.json
21c33529f9606b3e6401bb26a1854ba9e25d1a654c740f92a2a8d325d9075e7d  releaselog-vectors/mutation/set-other-log-index.json
670a9a34f42b33dddb9201f62fa0d638dcc8b5306e59f187a57da2160e4bc6da  releaselog-vectors/synthetic/config.json
7fa39791539744226eb1207c73fdac75500cf909f7703462b510ad489816385c  releaselog-vectors/synthetic/trusted_root.json
8944c466cd00ce5d606f310e954b8d13fdd4d65d598062b3ecc05de6d310ad6f  vectors/release.json
```
