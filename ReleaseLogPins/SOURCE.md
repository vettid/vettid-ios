# Release log pins (production): `releaselog-pins-production/`

The values a production build pins for the release log check (VAULT-MESSAGING §11.10.1 "What is pinned"; IOS-PLAN
§4.22; VAULT-RELEASES §7.1 "Cutover, per channel", step 2). The folder is a resource of the VettID app target in the Release
configuration only (project.yml: EXCLUDED_SOURCE_FILE_NAMES in Debug, DevStack and Staging), so a build carries its own
environment's root and never another's (VAULT-RELEASES §7.1; IOS-PLAN §4.22). A staging pin later goes in a folder
`releaselog-pins-staging/` beside it, excluded the other way round. scripts/release-check.sh refuses the production root in a
Staging archive and a staging root in a Release archive.

- `releaselog-pins-production/trusted_root.json`: Sigstore's public TrustedRoot (`https://rekor.sigstore.dev`), copied unchanged from
  vettid.org `vault/release-log/production/trusted_root.json` at commit d93357045d5dd805551ba9cc41b38c2c8eeed377
  (master; added in ad6862b, vettid/vettid.org#755).
  - size: 6,787 bytes
  - sha256: `6494e21ea73fa7ee769f85f57d5a3e6a08725eae1e38c755fc3517c9e6bc0b66`
- `releaselog-pins-production/pins.json`: written here (not a vettid.org file): the channel, its Rekor host and its cutover serial
  `C` = 1 (VAULT-RELEASES §7.1 step 2), which `ReleaseLogPinned.production(in:)` loads and checks against its constants and
  which scripts/release-check.sh reads from the compiled app. (chosen; not in the spec)

The same bytes as `Tests/VettIDAttestationTests/Resources/releaselog/sigstore-trusted-root.json` (a test holds them equal).
