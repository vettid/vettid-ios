# Test vectors (copied, do not edit)

The files in `vectors/` are copied verbatim from vettid-vault `testdata/vectors/`
(VAULT-MESSAGING §16, IOS-PLAN §7). They are the authoritative cross-implementation
vectors: the Swift code must reproduce every value byte for byte. All keys and seeds
in them are fixed, public and TEST-ONLY. A vector that no longer matches is a
stop-and-report item, never a skip.

- Source repository: github.com/vettid/vettid-vault
- Source commit (`main` when copied): 1ef2dd9ec68627a80e18d665032fcd58e3a61a1d
- Last commit touching `keys.json`: 7eb063767ad7dfd5dc4128ba1e90b3a71fc514b6
- Copied: 2026-10-17 (`keys.json`, for I0.3).
- `hpke.json`, `envelope_sealed.json`, `envelope_session.json`: copied 2026-10-17 from the same commit, for I0.4;
  last commit touching them df79ca9fbc4b5cb8f3d08c17285c819e71b5fc07. Byte for byte the files vettid-android
  checks (its `SOURCE.md` lists the same hashes).
- `handshake.json` (last commit touching it 19c03153e2ecda009f449cb26d13929f34085783) and `invite.json`
  (df79ca9fbc4b5cb8f3d08c17285c819e71b5fc07): copied 2026-10-17 from the same commit, for I0.5; the same hashes as
  vettid-android's.
- `altchan.json` and `release.json` (last commit touching them 7480651a1c55a4827bbc36ee4807383bd9f47e49, "Release R
  3/3", vettid-vault #101): copied 2026-10-17 from the same commit, for I0.6. Newer than vettid-android's copies,
  which predate that commit: the unlock vector now carries release R's `unlock_secret` (the request body and the
  signing string's last line), and `release.json`'s `unlock_with_update` changed the same way.
- `unlock.json` and `recovery.json` from `testdata/vectors/`, and `verdicts.json` from `testdata/passwords/` (last
  commit touching them 3c260362ced30aaf0d061cf686708bf59ed47f37): copied 2026-10-17 from commit
  7f2c5b7bd8c6c04b6f46df610a6aa1f4d29104fe, for I0.7; the files above are unchanged at that commit. The iPhone's
  unlock secret (VAULT-MESSAGING 0.35.0 §11.14.1 "On an iPhone") has no vector file yet: `ReleaseRTests.swift`
  checks the values §16 states for it.
- `blob.json` and `attachment.json` (last commit touching them d95fb2fe65c81638b8f0bff6d05e5002549cf92d): copied
  2026-10-17 from commit 7f2c5b7bd8c6c04b6f46df610a6aa1f4d29104fe, for I0.8; the same hashes as vettid-android's.
- `vote.json` is `testdata/vote/vectors.json` (VAULT-MESSAGING 0.81.0 §10.19, BALLOT-PROTOCOL §8.2: the Merkle
  trees, the ballot leaf, the rows and the results of a vote; last commit touching it
  be69f910f6432a5efd4515928e0df181d1183671): copied 2026-10-31 from commit a8a968e465ca2700d23d0f4ae6d93b2813a95b93
  (the merge of vettid-vault #174), for the first votes PR; the same hash as vettid-android's copy.
- `calls.json` (VAULT-MESSAGING §10.10: the call key agreement, the shares of both roles, the vault-signed ICE
  configurations, glare, and (C2, 0.88.16) form 2 of the shares naming both members, form 2's `k_call` and the key
  confirmation; last commit touching it 74bb8c42fa0b37c03bb090087fb17dc3d21e2c0b, vettid-vault #226): copied
  2026-11-27 from commit f92c0702621cbf91902ae661c64d25ae3acf2b83 (`main`), for calls C2 (`CallForm2VectorsTests.swift`); the same hash as
  vettid-android's copy. The C1 values are unchanged (only its `description` and the new members differ).
- `connauth_document.json` (VAULT-MESSAGING 0.89.0 §10.4 "Approval documents"; last commit touching it
  9f23d2c0cb23eb6fae04263213544e578186ff57, vettid-vault #262): copied 2026-11-16 from that commit. `JcsTests.swift`
  checks its document's canonical form, hash and document-form signature; VettIDData's `ApprovalDocumentTests.swift`
  reads the same file for the app's checks.
- (C4) `calls.json` copied again, 2026-12-01, from vettid-vault `main` commit f3c9aa4d6f890295bdfde7bab43cbdb7d7499b54 (the
  last commit touching it): it now carries the `update` member (`call.update`'s `mu`, `update_sig`, `vouch` message and
  `vault_sig` for the seq 1 offer and answer, seq 2 and seq 12 with media "audio", and `must_not_verify` rows). Every value
  the earlier copy had is unchanged (only the `description` text and the new `update` member differ).
  `CallUpdateVectorsTests.swift` reads the `update` rows from the file and checks that they equal the values VAULT-MESSAGING
  0.98.0 §16 prints. The file carries no video direction key or frame key rows: those stay written into
  `CallForm2VectorsTests.swift` from the specification text (vettid/vettid.org commit 58df40c).
- `identity_rotate.json` (vettid-vault #449, `identity.rotate` statements and chains, VAULT-MESSAGING §3.4 and §3.4.1):
  copied 2026-12-30 from commit 4eef99f0277df513c358b7b107901d27c4d9fbf2 (`main`), last commit touching it
  d2a7c02f45f0c652d3564aceb8a0a5fed7321fb9. `RekeyRotationsTests.swift` builds a vault's rekey from its keys and statements.
- `rekey_rotations.json` (vettid-vault #452, VAULT-MESSAGING §6.5 and §3.4.1 S8 and "A device or agent and its vault's links"):
  copied 2026-12-31 from commit 4eeb1894ff6c9c4eb05577d64bcab2d32d164701 (`main`, the merge of #452, also the last commit
  touching it). `RekeyRotationsVectorsTests.swift` answers its five completing cases byte for byte and refuses the five
  others (`hs.fin` is checked, not produced);
  VettIDVault's `RekeyRotationsVectorsTests.swift` runs the nine `init_*` cases through the device. `handshake.json`,
  `keys.json` and `identity_rotate.json` are unchanged at that commit (same hashes).
- Each later PR adds the files it checks.

To refresh: copy the files again from a newer vettid-vault commit, update the commits
above and the hashes below, and run `swift test --package-path Packages/VettIDCrypto`.

`sha256sum` of the copied files:

```
3a21d9d6de082476eab7744ad971f31cb47806378c5abc34e07c7839c7ff34c5  altchan.json
a8d86c76b9469f26526f8238d41bd07a6b74fcce3da6035879fc5910c5f36427  attachment.json
a890582a80e24cea9e10523f01f2f0040924aa47cd66cd8c442c0a1577e284b3  blob.json
21c86de90cbf2d9ef1e8c271b824c7ea06d597eff2cceed1ad314a284557ab60  calls.json
eb5cda1bae3eadc90116f0eb615290701482fff8b03483cd5c288324cef5b496  connauth_document.json
3ab4f20eebb3ec621e97d3b03705c8b3851312e99e227d423e8f0e6066887360  envelope_sealed.json
8cbf6324c294e6c99011bd3bd5f875fcd329cbe7be1e354b7be06f3c03044827  envelope_session.json
9b69503b507fd117ab3d6a66368cb60bb24e09286867921a6f473fb476fb0577  handshake.json
08fa20d793577a27196f37e9fe5f5222bbcd90e5adabc015679be3d98b47b226  hpke.json
ba91cf51827fec81dfa900192b1da068d3db4786d3be999e899d12cf47537aff  identity_rotate.json
6d7be9ba65f8426070ee54f0ea6ed84fed1e49c54eb31e09a1e177d3d5286d2f  invite.json
568c65595189051a6297653511acb27c88fed17257b985af070342d5bfc1660e  keys.json
157f89fb392ffb74f5cc76671f19b011cf8edd048faecc2ebf3a3d4b948d5eb4  recovery.json
1526cd629b38d1f32562734933f1d89b2af7bb4b3d07e9ce91c30caf3a3a7e77  rekey_rotations.json
8944c466cd00ce5d606f310e954b8d13fdd4d65d598062b3ecc05de6d310ad6f  release.json
0073c578252ba87960b74f6a1825b6dbb06f8762c77b7f8003d380b48c373905  unlock.json
09540a0c78b03fb03cfdee762066a9f1171419d2958798b5b4cf054f7dda66a5  verdicts.json
4afcaebdc9da8b6f6d26f6a469cfffe24797ce573163617fb4301d192627319e  vote.json
```
