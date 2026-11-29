# TestFlight: VettID Staging

How a build of **VettID Staging** (`com.vettid.app.staging`, the Staging configuration) reaches testers on
TestFlight, for phase I4 of [IOS-PLAN](https://github.com/vettid/vettid.org/blob/master/docs/IOS-PLAN.md) §8.

VettID Staging goes to **internal testers only** and is never released (IOS-PLAN ID13, §10 step 4).
- Testers are users of the App Store Connect team, in its internal TestFlight group.
- No build goes through Beta App Review.
- There is no public link.

The tester list, the App Store Connect record and every upload are the owner's.

## 1. Before archiving

1. **Master is green.** Every CI check of the commit to archive has passed.
2. **The release check passes on that commit:**

   ```bash
   scripts/release-check.sh --self-test
   ```

   It archives the Release and Staging configurations unsigned. It fails if either app carries:
   - a TEST-only marker, a dev-stack address or the other environment's hosts;
   - the VAULT-MESSAGING §16 TEST manifest key.

   It also fails if either app lacks:
   - its own account host;
   - the Secure Enclave phone key;
   - the `public.json` document type that a canary manifest opens with;
   - its app icon or `PrivacyInfo.xcprivacy`.

   `--self-test` also checks that the check fails on a planted TEST string and a planted staging host.
3. **Export compliance** is answered in the build: `ITSAppUsesNonExemptEncryption = NO` (`project.yml`). App Store
   Connect then asks nothing at upload. A build that changes the app's encryption needs the owner's answer again.

## 2. Archive and upload

```bash
scripts/testflight-archive.sh Staging
```

The script:
- archives the Staging configuration, signed by Xcode's automatic signing with the account Xcode is signed in to;
- sets the build number to the UTC time (`yyyymmddHHMM`);
- checks that the archive holds `PrivacyInfo.xcprivacy` and the build number.

`MARKETING_VERSION` stays as `project.yml` has it.

The owner uploads it: Xcode → Window → Organizer → Archives → the new archive → **Validate App**, then **Distribute
App** → App Store Connect → Upload.

When the build is processed, add it to the internal group and set its **What to Test** (§4).

## 3. App Privacy

The App Store Connect answers must match `App/PrivacyInfo.xcprivacy`. If they differ, change whichever is wrong in
the same release.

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
- **What the app says to the member** about Apple (IOS-PLAN ID18), in Help → Privacy: "When you set up, move or
  recover a vault, your iPhone asks Apple to vouch for the VettID app. Apple learns that VettID was set up on an
  iPhone, nothing about your vault."

## 4. What to Test

TestFlight shows this text to the testers with each build. Start from the template, and list in **This build** what
changed since the last build the group had (the merged PRs' titles, in plain words).

> VettID Staging connects to the staging vault service, not to production. Use only test data: no real passwords,
> codes or personal documents.
>
> **This build:** <what changed, one line each>
>
> **Please try:**
> - Set up a vault with the enrollment code you were sent, or unlock the one you have.
> - The daily check, when the app asks for it.
> - Connections, messages and calls with another test member.
> - Locking the vault, and unlocking it again.
>
> **Report a problem** with the TestFlight app: VettID → **Send Beta Feedback**. Say what you did, what you expected
> and what happened. VettID hides its secret screens from screenshots, so describe those in words. Never include your
> PIN, password, recovery or enrollment codes, or a safety code, in a report.

## 5. A canary manifest on the iPhone

This is the iPhone counterpart of RUNBOOK's "Canary manifest on the test phone" (VAULT-RELEASES §10.1 step 9;
VAULT-MESSAGING §11.10.1). Before a new vault release is published, the canary iPhone tests it with the release's
signed manifest, loaded into the app by hand. The app verifies the manifest under the keys the build pins. It uses
the manifest only while that manifest is newer than the published one.

Use the Staging build (TestFlight or Xcode) with the staging served document, or the Release build with the
production one. Each app keeps its own canary manifest.

The document must stay private until it is published (VAULT-MESSAGING §13.9): anyone holding it could move their own
vault into the unpublished release. Don't put it on a public URL, in an email, a chat or a cloud drive.

1. **Get it onto the iPhone privately.** Use AirDrop from the Mac that holds it, or Finder's file sharing over the
   cable into **Files** → On My iPhone.
2. **Open it with VettID.**
   - From AirDrop or Files: **Share** → **VettID**, or **Open in VettID**. The app declares JSON files only as an
     alternate viewer, so it is never their default app and only shows up when chosen.
   - In the app instead: Settings → Attestation → **Load a test release manifest**, then choose the file.
3. **Check the dialog.** **Use a test release manifest?** shows the serial, the signing key and the releases it
   lists. Check them against the `sign` output:
   - serial `<s>`;
   - the key: staging `e9b3a403423120ac`; production as in RUNBOOK (key A `4353463f85c4012f`, key B
     `1abd49da96970b6e`);
   - release N `active`, with the earlier releases.

   Tap **Use it** only if they match. If the app refuses the file, it says why:
   - "It is not signed with a key this app trusts." (wrong build for the document);
   - "It is older than the release list this phone already uses.";
   - "VettID has already published this release list or a newer one, so it is not needed.";
   - "It is not a VettID release manifest."
4. **Delete the copy.** If you saved one in Files, delete it there. The app keeps its own copy, and removes the file
   iOS handed it from its inbox once read. Settings → Attestation now shows **Test release manifest** with the serial
   and the key.
5. **Run the canary** (VAULT-RELEASES §10.1 step 9).
6. **Then either:**
   - **publish**: nothing more is needed on the phone. Once the published list is as new as the test one, the app
     uses the published list;
   - or **stop**: Settings → Attestation → **Stop using the test manifest**.

## 6. Done

The owner installs the build from TestFlight and accepts it (IOS-PLAN §8 I4 exit).
