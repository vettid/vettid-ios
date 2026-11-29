# TestFlight: VettID Staging

How a build of **VettID Staging** (`com.vettid.app.staging`, the Staging configuration) reaches testers on
TestFlight, for phase I4 of [IOS-PLAN](https://github.com/vettid/vettid.org/blob/master/docs/IOS-PLAN.md) §8.

VettID Staging goes to **internal testers only** and is never released (IOS-PLAN ID13, §10 step 4).
- Testers are users of the App Store Connect team, in its internal TestFlight group.
- No build goes through Beta App Review.
- There is no public link.

IOS-PLAN §8 I4 still says "TestFlight external testing of VettID Staging". The owner chose internal only, as ID13
says; the plan's I4 text is the owner's to align.

The tester list, the App Store Connect record and every upload are the owner's.

## 1. Before archiving

1. **The commit is checked.** Every CI check of the commit to archive has passed. The `release-check` job runs
   `scripts/release-check.sh --self-test` on it. To run it locally:

   ```bash
   scripts/release-check.sh --self-test
   ```

   The script archives the Release and Staging configurations unsigned. Among its checks, it fails if either app:
   - carries a TEST-only marker, a dev-stack address, or the other environment's hosts;
   - carries the VAULT-MESSAGING §16 TEST manifest key;
   - has another bundle id;
   - isn't signed for App Attest's production environment;
   - lacks its own account host, the Secure Enclave phone key, or the `public.json` document type that a canary
     manifest opens with;
   - lacks its app icon or a complete privacy manifest.

   With `--self-test`, it also checks that it refuses planted copies of the failures it guards against.
2. **Archive from a clean checkout of that commit.** `scripts/testflight-archive.sh` doesn't check the tree.
3. **Export compliance** is answered in the build: `ITSAppUsesNonExemptEncryption = NO` (`project.yml`). App Store
   Connect then asks no export-compliance question for the build. A build that changes the app's encryption needs the
   owner's answer again.

## 2. Archive and upload

```bash
scripts/testflight-archive.sh Staging
```

The script:
- archives the Staging configuration, signed by Xcode's automatic signing with the account Xcode is signed in to;
- sets the build number to the UTC time: year, month, day, hour, minute;
- checks that the archive holds `PrivacyInfo.xcprivacy` and the build number.

`MARKETING_VERSION` stays as `project.yml` has it.

The owner uploads it: Xcode → Window → Organizer → Archives → the new archive → **Validate App**, then
**Distribute App** → **TestFlight Internal Only**. That option keeps the build out of external testing and App Store
submission, as ID13 wants. The names of Xcode's options change between versions.

When the build is processed, add it to the internal group and set its **What to Test** (§4).

## 3. App Privacy

App Store Connect asks for the App Privacy answers before an App Store submission, not for TestFlight. They matter for
the VettID record (`com.vettid.app`), and the Staging record can mirror them.

The answers must match `App/PrivacyInfo.xcprivacy`, whose data types and reason codes the release check reads. If
they differ, change whichever is wrong in the same release.

| Data type | Collected | Linked to the user | Used for tracking | Purpose |
|---|---|---|---|---|
| Name | Yes | Yes | No | App Functionality |
| Email Address | Yes | Yes | No | App Functionality |
| User ID | Yes | Yes | No | App Functionality |
| Device ID | Yes | Yes | No | App Functionality |

- **Tracking:** none (`NSPrivacyTracking` is false, and there are no tracking domains).
- **Required-reason APIs** (declared in the manifest; not asked in App Store Connect):
  - `UserDefaults`, reason CA92.1;
  - file timestamps, reason C617.1.
- **What the app tells the member** about Apple (IOS-PLAN ID18), in Help → Privacy: "When you set up, move or
  recover a vault, your iPhone asks Apple to vouch for the VettID app. Apple learns that VettID was set up on an
  iPhone, nothing about your vault."

## 4. What to Test

TestFlight shows this text to the testers with each build. It is plain text, so paste it as it is. List under "This
build" what changed since the group's last build: the merged PRs' titles, in plain words.

```text
VettID Staging connects to the staging vault service, not to production. Use only test data: no real passwords,
codes or personal documents.

This build:
- <what changed, one line each>

Please try:
- Set up a vault with the enrollment code you were sent, or unlock the one you have.
- The daily check, when the app asks for it.
- Connections, messages and calls with another test member.
- Locking the vault, and unlocking it again.

Report a problem with the TestFlight app: VettID > Send Beta Feedback. Say what you did, what you expected and what
happened. By default VettID hides its secret screens from screenshots, so describe those in words. Never include
your PIN, password, recovery or enrollment codes, or a safety code, in a report.
```

## 5. A canary manifest on the iPhone

This is the iPhone counterpart of RUNBOOK's "Canary manifest on the test phone" (VAULT-RELEASES §10.1 step 9;
VAULT-MESSAGING §11.10.1). Before a new vault release is published, the canary iPhone tests it with the release's
signed manifest, loaded into the app by hand. The app verifies the manifest under the keys the build pins, and it
uses the manifest only while that manifest is newer than the published one.

Pick the build that pins the document's key:
- for the staging served document, the Staging configuration (TestFlight or an Xcode archive) or Debug, which also
  pins the staging key;
- for the production one, the Release build.

Each installed app keeps its own canary manifest.

The document must stay private until it is published (VAULT-MESSAGING §13.9): anyone holding it could move their own
vault into the unpublished release. Don't put it on a public URL, in an email, a chat or a cloud drive.

The Attestation screen is at Settings → Security → Advanced security → **Attestation**.

1. **Get the file to the iPhone privately**, by AirDrop from the Mac that holds it. When the iPhone asks which app to
   open it with, choose VettID; otherwise save it to Files.
2. **Open it with VettID**, in either way:
   - from AirDrop or Files: **Share** → **VettID**, or **Open in VettID**. The app declares JSON files only as an
     alternate viewer, so it is never their default app and appears only when chosen;
   - in the app: Attestation → **Load a test release manifest**, then choose the file.
3. **Check the dialog.** **Use a test release manifest?** shows the serial, the signing key and the releases it
   lists. Check them against the `sign` output:
   - serial `<s>`;
   - the key: staging `e9b3a403423120ac`; production key A `4353463f85c4012f` or key B `1abd49da96970b6e`;
   - release N `active`, with the earlier releases.

   Tap **Use it** only if they match. If the app refuses the file, **This file cannot be used** says why:
   - "It is not signed with a key this app trusts." (the wrong build for the document);
   - "It is older than the release list this phone already uses.";
   - "VettID has already published this release list or a newer one, so it is not needed.";
   - "It is not a VettID release manifest.";
   - "It could not be checked. Try again."
4. **Delete any copy you saved in Files.** The app keeps its own copy, and removes the file iOS handed it once it has
   read it. Attestation now shows **Test release manifest** with the serial and the key.
5. **Run the canary** (VAULT-RELEASES §10.1 step 9).
6. **Then either:**
   - **publish.** Nothing more is needed on the phone. Once the published serial reaches the canary's, the app drops
     the test manifest, and Attestation no longer shows it;
   - or **stop.** Attestation → **Stop using the test manifest**, and confirm **Stop using the test manifest?**. The
     published list is used again. A vault on the unpublished release can't be unlocked from this phone until VettID
     publishes a newer list. The phone has seen serial `<s>`, so a vault it opened in the canary opens again only
     once a serial above `<s>` is published. For a canary that fails, see RUNBOOK "Publishing a manifest".

## 6. Done

The owner installs the build from TestFlight and accepts it (IOS-PLAN §8 I4 exit).
