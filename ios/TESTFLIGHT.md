# PullYard Mobile → TestFlight (runbook for Claude)

This file is the complete approach: how to ship, how it is set up, how to fix it, and the full text of every
script (§8). It tells an agent how to ship a PullYard Mobile (iOS) build to TestFlight from start to finish,
without asking the user anything. Everything below has been set up and verified; build 1 was uploaded
this way on 2026-12-14.

**Trigger.** The user says something like "дай билд на TS", "закинь в TestFlight", "загружай в тс",
"upload to TestFlight". Run the flow below right away; do not ask for confirmation.

---

## 1. The whole flow (one command)

```sh
cd /Users/raffazatyan/OtherProjects/pullyard/ios
./scripts/upload-testflight.sh
```

Run it with a long timeout (up to 10 min). In a Bash tool call use `timeout: 600000`. The description
should be something like "Archive and upload PullYard Mobile to TestFlight".

What the script does, in order:

1. Reads the build number from the line in `ios/project.yml` that ends with `# bump`
   (`CURRENT_PROJECT_VERSION: "N"   # bump: ...`), writes `N+1` back and prints `Build number: N -> N+1`.
2. Runs `xcodegen generate`, which regenerates `PullYardMobile.xcodeproj` from `project.yml`.
3. Archives the `PullYardMobile` scheme in the Release configuration for `generic/platform=iOS`
   to `ios/build/PullYardMobile.xcarchive`. Log: `ios/build/archive.log`.
4. Exports an `.ipa` with `scripts/ExportOptions-Export.plist` to `ios/build/upload/`.
   Log: `ios/build/export.log`.
5. Uploads the `.ipa` with `xcrun altool --upload-app`, using the Apple ID and app-specific password
   stored in the login Keychain. Log: `ios/build/upload.log`.
6. If altool fails, it retries the upload with `xcodebuild -exportArchive` and
   `scripts/ExportOptions-Upload.plist` (`destination=upload`) plus `-allowProvisioningUpdates`, which uses
   the Apple ID signed in to Xcode.
7. On success it prints `Uploaded build N — appears in TestFlight after processing (~5-15 min).`

Success = exit code 0 and that last line. The build shows up in App Store Connect → Pullyard →
TestFlight after Apple finishes processing it (usually 5–15 min).

### After a successful upload
- Optional check: confirm the build is iPhone-only and has the right number:
  ```sh
  plutil -p ios/build/PullYardMobile.xcarchive/Products/Applications/*.app/Info.plist \
    | grep -A2 -E 'UIDeviceFamily|"CFBundleVersion"'
  ```
  You should see `UIDeviceFamily => [ 0 => 1 ]` and `CFBundleVersion => "N"`.
- Tell the user the build number and roughly when it will appear in TestFlight.
- `project.yml` now holds the new build number. Do **not** commit it unless the user asks you to commit.
- The script cannot set TestFlight "What to Test" notes (there is no App Store Connect API key).
  If notes are wanted, write them and give them to the user to paste in App Store Connect.

### If it fails
- **Archive or export failed.** Read the `error:` lines the script prints, then the log it names.
  Fix the cause, put the build number back to its previous value (the line ending in `# bump`), and rerun.
- **Upload failed.** A failed upload does **not** use up the build number in App Store Connect.
  Put the number back to the previous value before you rerun, so numbering has no gaps.
- **Two consecutive runs after a successful upload** must use different numbers. Never reuse a number
  that has already reached App Store Connect. If unsure, look in App Store Connect → TestFlight, or bump.

---

## 2. Known errors and fixes

| Symptom | Cause | Fix |
|---|---|---|
| `Invalid bundle ... orientations ... to support iPad multitasking` (error 90474) | The app was built with iPad support (`UIDeviceFamily` includes 2). XcodeGen gives every target `TARGETED_DEVICE_FAMILY = 1,2` by default, and that overrides the project-level setting. | Keep `TARGETED_DEVICE_FAMILY: "1"` in the `settings.base` of **each** target (app, widget, share) in `project.yml`. It is already there; do not remove it. |
| `No orientations were specified` | `UISupportedInterfaceOrientations` is missing. | `INFOPLIST_KEY_UISupportedInterfaceOrientations` and `..._iPhone: UIInterfaceOrientationPortrait` are in `project.yml`; keep them. |
| `No Account for Team "N37MBH85DV"` / `No profiles for 'com.pullyard.mobile'` in Xcode | Expected. The user's Apple ID is Admin on an Individual account and has no Certificates/Profiles access in Xcode. | Do not switch to automatic signing for Release. Release uses manual signing with the installed profiles (see §3). Debug builds keep automatic signing. |
| `Provisioning profile "Pullyard by Vache..." not found` / `doesn't include signing certificate` | Profile missing or expired, or it was regenerated with a new UUID. | Ask the user to download it again from developer.apple.com → Profiles, then double-click the `.mobileprovision`. Check for copies in `~/Downloads/Pullyard_by_Vache*.mobileprovision` first. See §3 for how to verify. |
| Upload hangs with no output, e.g. "Waiting for App Store Connect analysis" | macOS is showing a Keychain dialog that asks for the Mac password (signing key or password access). | You cannot answer it. Tell the user to find the dialog, type the Mac password, and click **Always Allow**. |
| `App Store Connect access for N37MBH85DV is required` (Xcode fallback path) | The Apple ID session in Xcode for Suren's team has expired. | User: Xcode → Settings → Apple Accounts → sign in again. Alternative: upload `ios/build/upload/*.ipa` with the Transporter app. |
| altool: authentication failed | The app-specific password was revoked or changed. | User creates a new one at appleid.apple.com, then stores it (see §4). Never print or read the password value. |
| `ENOSPC` / disk full | `ios/build/dd-archive` (DerivedData) grows large. | `rm -rf ios/build/dd-archive` and rerun. |

---

## 3. Signing setup (already done; read only when something breaks)

- **Team:** Suren Galoyan, Team ID `N37MBH85DV`, Individual paid account. The user's Apple ID is
  **Admin** there. That gives App Store Connect access (uploads, TestFlight) but **no**
  Certificates/IDs/Profiles access in Xcode. Profiles are made by hand on developer.apple.com in a
  browser.
- **Certificate:** `Apple Distribution: Suren Galoyan (N37MBH85DV)`, with its private key in the login
  Keychain on this Mac. Check it:
  ```sh
  security find-identity -v -p codesigning | grep "Apple Distribution: Suren Galoyan"
  ```
- **App Store provisioning profiles** (Release only):

  | Target | Bundle ID | Profile name |
  |---|---|---|
  | PullYardMobile | `com.pullyard.mobile` | `Pullyard by Vache` |
  | PullYardWidget | `com.pullyard.mobile.widget` | `Pullyard by Vache Widget` |
  | PullYardShare | `com.pullyard.mobile.share` | `Pullyard by Vache Share` |

  `PullYardMobileTests` (`com.pullyard.mobile.tests`) is not shipped and has no profile.

- **Where signing is configured.** The values must match in both places:
  - `ios/project.yml`: each shipped target has `settings.configs.Release` with
    `CODE_SIGN_STYLE: Manual`, `CODE_SIGN_IDENTITY: "Apple Distribution"`,
    `PROVISIONING_PROFILE_SPECIFIER: "<profile name>"`, and simulator overrides set to empty or `-`.
    `DEVELOPMENT_TEAM: N37MBH85DV` is in the project-level `settings.base`.
  - `ios/scripts/ExportOptions-Export.plist` and `ExportOptions-Upload.plist`: `provisioningProfiles`
    maps each bundle ID to its profile name.
- **Check which profiles are installed:**
  ```sh
  for f in ~/Library/Developer/Xcode/UserData/Provisioning\ Profiles/*.mobileprovision; do
    p=$(security cms -D -i "$f" 2>/dev/null)
    a=$(echo "$p" | plutil -extract Entitlements.application-identifier raw - 2>/dev/null)
    case "$a" in *pullyard*)
      echo "$(echo "$p" | plutil -extract Name raw -) | $a | expires $(echo "$p" | plutil -extract ExpirationDate raw -)";;
    esac
  done
  ```
  The current profiles expire on 2027-11-12.
- **Install a profile:** double-click the `.mobileprovision`, or copy it to
  `~/Library/Developer/Xcode/UserData/Provisioning Profiles/<UUID>.mobileprovision`.
- **Adding a capability** (App Groups, Push, and so on) means: enable it on the App ID on
  developer.apple.com, have the user regenerate and download the profile, install it, and add the
  entitlement in `project.yml`. Profile names stay the same, so no config change is needed.

---

## 4. Upload credentials

- altool reads a **generic password** from the login Keychain:
  - service `PULLYARD_TF` (default); override with `PULLYARD_TF_SERVICE=<service>`;
  - account = the Apple ID email;
  - password = an app-specific password from appleid.apple.com, in the format `xxxx-xxxx-xxxx-xxxx`.
- Check that it exists (prints the account only, never the password):
  ```sh
  security find-generic-password -s PULLYARD_TF | grep acct
  ```
- If the user needs to store a new one, they run this themselves (it prompts for the password, so it
  never appears in chat or shell history):
  ```sh
  security add-generic-password -U -s PULLYARD_TF -a "<apple-id-email>" -w
  ```
- If the item is missing, the script skips altool and uploads with the Apple ID signed in to Xcode
  (step 6 of §1). That works as long as the Xcode session for the team is valid.
- **Never** read, print or log the password (`-w` output). Check only that the item exists.

---

## 5. App facts that matter for App Store validation

- Display name `PullYard`. App Store Connect app name: "Pullyard". Bundle `com.pullyard.mobile`.
- Version: `MARKETING_VERSION` in `project.yml` (`1.0.0`). Build: the `# bump` line.
  Bump `MARKETING_VERSION` only when the user asks for a new version.
- iPhone only (`TARGETED_DEVICE_FAMILY: "1"` on every target), portrait only, iOS 17.5+.
- `ITSAppUsesNonExemptEncryption = NO`, so App Store Connect does not ask the export-compliance question.
- Usage descriptions (camera, microphone, speech recognition, local network) are set in `project.yml`.
- `PY_GITHUB_CLIENT_ID` (GitHub OAuth device flow) is optional. The script fills it from
  `$PULLYARD_GITHUB_CLIENT_ID` or `<repo>/.github-oauth-client-id`, which is git-ignored. If it is empty,
  users can enter their own client ID in the app.
- Swift package `IrohLib` (iroh-ffi 1.2.0) is resolved during the archive. The first run downloads it and
  is slower.

---

## 6. Rules

- Edit `project.yml`, never `PullYardMobile.xcodeproj` directly. The script regenerates the project,
  so changes made in Xcode's UI are lost.
- Keep Debug on automatic signing so the user can still run the app on their own phone from Xcode.
- Do not commit or push unless the user asks.
- If you hit a new failure and fix it, add a row to the table in §2.

---

## 7. First-time setup from zero (how this flow was built)

Use this if the setup is lost (new Mac, new team, new app) or you need a similar flow for another target.
The steps follow the order they were actually done in.

1. **App Store Connect app.** App Store Connect → Apps → "+" → New App: platform iOS, name "Pullyard",
   bundle ID `com.pullyard.mobile`, any SKU. This requires the App ID from step 3 to exist.
2. **Team ID in the project.** Set `DEVELOPMENT_TEAM` in the project-level `settings.base` of `project.yml`
   to the team that owns the App Store Connect app (`N37MBH85DV`). Find a team ID with
   `security find-identity -v -p codesigning`: the value in parentheses of an
   `Apple Distribution: <Team>` identity is the team ID.
3. **App IDs.** The user creates these on developer.apple.com → Identifiers, with no capabilities
   (the app uses no App Groups, Push or Associated Domains):
   `com.pullyard.mobile`, `com.pullyard.mobile.widget`, `com.pullyard.mobile.share`.
4. **Distribution certificate.** `Apple Distribution: Suren Galoyan` must be in the login Keychain *with its
   private key*. If it is missing: Keychain Access → Certificate Assistant → Request a Certificate from a CA
   (save to disk) → developer.apple.com → Certificates → "+" → Apple Distribution → upload the CSR →
   download the `.cer` and double-click it.
5. **Profiles.** The user creates them on developer.apple.com → Profiles → "+" → **App Store Connect**
   distribution, one per App ID, each with the certificate from step 4. Names must match exactly:
   `Pullyard by Vache`, `Pullyard by Vache Widget`, `Pullyard by Vache Share`. They download them and
   double-click each one. Check with the loop in §3.
6. **Manual Release signing in `project.yml`.** Add a `configs: Release:` block to every shipped target
   (snippet in §8.4). Debug keeps automatic signing.
7. **App Store requirements in `project.yml`.** Add `TARGETED_DEVICE_FAMILY: "1"` to each target's
   `settings.base` and the portrait orientation keys (snippet in §8.4).
8. **Build number.** The project-level `CURRENT_PROJECT_VERSION` line must end with
   `   # bump: ...` (three spaces, then `# bump`). The script finds the line by that marker.
9. **Scripts.** Create the three files from §8.1–§8.3 under `ios/scripts/` and run
   `chmod +x ios/scripts/upload-testflight.sh`.
10. **Upload credentials.** The user stores the app-specific password in the Keychain (§4). This is optional;
    without it the Xcode account is used.
11. **Run** `./scripts/upload-testflight.sh` (§1).

---

## 8. Files (full contents)

These are the exact current files. If a file is missing or broken, recreate it from here. If you change a
file, update this section too.

### 8.1 `ios/scripts/upload-testflight.sh`

````zsh
#!/bin/zsh
# Bump the iOS build number, archive (Release, App Store signing) and upload PullYard Mobile
# to App Store Connect / TestFlight under Suren Galoyan's team (N37MBH85DV).
# Signing: manual, "Apple Distribution" cert + "Pullyard by Vache" profiles (see project.yml, Release config).
# Upload auth: altool with an app-specific password kept in the login keychain
# (generic password, service $PULLYARD_TF_SERVICE, default "PULLYARD_TF"; account = the Apple ID).
# The first run may show a keychain prompt: Mac password → "Always Allow".
# No keychain item / altool refused → falls back to the Apple ID signed in to Xcode.
# GitHub OAuth client ID: $PULLYARD_GITHUB_CLIENT_ID or ../.github-oauth-client-id, if present.
set -euo pipefail
cd "${0:A:h}/.."

KEYCHAIN_SERVICE=${PULLYARD_TF_SERVICE:-PULLYARD_TF}
apple_id=$(security find-generic-password -s "$KEYCHAIN_SERVICE" 2>/dev/null | sed -nE 's/^ *"acct"<blob>="(.*)"$/\1/p' || true)
client_id="${PULLYARD_GITHUB_CLIENT_ID:-$(cat ../.github-oauth-client-id 2>/dev/null || true)}"

cur=$(grep -m1 -E '^ +CURRENT_PROJECT_VERSION: "[0-9]+"   # bump' project.yml | grep -oE '"[0-9]+"' | tr -d '"')
next=$((cur + 1))
sed -i '' -E "s/^( +CURRENT_PROJECT_VERSION: )\"$cur\"(   # bump)/\1\"$next\"\2/" project.yml
echo "Build number: $cur -> $next"

mkdir -p build
xcodegen generate >/dev/null
rm -rf build/PullYardMobile.xcarchive build/upload build/upload-xcode
xcodebuild -project PullYardMobile.xcodeproj -scheme PullYardMobile -configuration Release \
    -destination 'generic/platform=iOS' -archivePath build/PullYardMobile.xcarchive \
    -derivedDataPath build/dd-archive PY_GITHUB_CLIENT_ID="$client_id" archive > build/archive.log 2>&1 \
    || { grep -E 'error:' build/archive.log | head -20; echo "ARCHIVE FAILED (build/archive.log)"; exit 1; }

xcodebuild -exportArchive -archivePath build/PullYardMobile.xcarchive \
    -exportOptionsPlist scripts/ExportOptions-Export.plist -exportPath build/upload \
    > build/export.log 2>&1 \
    || { grep -iE 'error' build/export.log; echo "EXPORT FAILED (build/export.log)"; exit 1; }

ipa=$(ls build/upload/*.ipa | head -1)
uploaded=false
if [[ "$apple_id" == *@* ]] && TF_PW=$(security find-generic-password -s "$KEYCHAIN_SERVICE" -w 2>/dev/null); then
    export TF_PW
    if xcrun altool --upload-app -f "$ipa" -t ios -u "$apple_id" -p @env:TF_PW > build/upload.log 2>&1; then
        uploaded=true
    else
        grep -iE 'error' build/upload.log | head -3
        echo "altool upload failed — falling back to the Xcode account"
    fi
    unset TF_PW
fi
if ! $uploaded; then
    # Fallback: upload with the Apple ID signed in to Xcode (Settings → Accounts).
    xcodebuild -exportArchive -archivePath build/PullYardMobile.xcarchive \
        -exportOptionsPlist scripts/ExportOptions-Upload.plist -exportPath build/upload-xcode \
        -allowProvisioningUpdates > build/upload.log 2>&1 \
        || { grep -iE 'error' build/upload.log; echo "UPLOAD FAILED (build/upload.log)"; exit 1; }
fi
echo "Uploaded build $next — appears in TestFlight after processing (~5-15 min)."
````

### 8.2 `ios/scripts/ExportOptions-Export.plist`

Used to export the `.ipa` locally (`destination = export`).

````xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>method</key>
	<string>app-store-connect</string>
	<key>destination</key>
	<string>export</string>
	<key>teamID</key>
	<string>N37MBH85DV</string>
	<key>signingStyle</key>
	<string>manual</string>
	<key>signingCertificate</key>
	<string>Apple Distribution</string>
	<key>provisioningProfiles</key>
	<dict>
		<key>com.pullyard.mobile</key>
		<string>Pullyard by Vache</string>
		<key>com.pullyard.mobile.widget</key>
		<string>Pullyard by Vache Widget</string>
		<key>com.pullyard.mobile.share</key>
		<string>Pullyard by Vache Share</string>
	</dict>
	<key>uploadSymbols</key>
	<true/>
	<key>manageAppVersionAndBuildNumber</key>
	<false/>
</dict>
</plist>
````

### 8.3 `ios/scripts/ExportOptions-Upload.plist`

Used by the fallback path to export and upload in one step with the Xcode account (`destination = upload`).
It differs from 8.2 only in `destination`.

````xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>method</key>
	<string>app-store-connect</string>
	<key>destination</key>
	<string>upload</string>
	<key>teamID</key>
	<string>N37MBH85DV</string>
	<key>signingStyle</key>
	<string>manual</string>
	<key>signingCertificate</key>
	<string>Apple Distribution</string>
	<key>provisioningProfiles</key>
	<dict>
		<key>com.pullyard.mobile</key>
		<string>Pullyard by Vache</string>
		<key>com.pullyard.mobile.widget</key>
		<string>Pullyard by Vache Widget</string>
		<key>com.pullyard.mobile.share</key>
		<string>Pullyard by Vache Share</string>
	</dict>
	<key>uploadSymbols</key>
	<true/>
	<key>manageAppVersionAndBuildNumber</key>
	<false/>
</dict>
</plist>
````

### 8.4 Signing-related parts of `ios/project.yml`

Project level (`settings.base`):

````yaml
settings:
  base:
    TARGETED_DEVICE_FAMILY: "1"
    MARKETING_VERSION: "1.0.0"
    CURRENT_PROJECT_VERSION: "1"   # bump: scripts/upload-testflight.sh raises it before every TestFlight upload
    PY_GITHUB_CLIENT_ID: ""
    DEVELOPMENT_TEAM: N37MBH85DV
````

Per target, using the app target as the example. The widget and share targets have the same
`TARGETED_DEVICE_FAMILY` and `configs.Release` block, with their own profile name. The orientation keys
are on the app target only.

````yaml
  PullYardMobile:
    settings:
      base:
        PRODUCT_BUNDLE_IDENTIFIER: com.pullyard.mobile
        TARGETED_DEVICE_FAMILY: "1"
        INFOPLIST_KEY_ITSAppUsesNonExemptEncryption: NO
        INFOPLIST_KEY_UISupportedInterfaceOrientations: UIInterfaceOrientationPortrait
        INFOPLIST_KEY_UISupportedInterfaceOrientations_iPhone: UIInterfaceOrientationPortrait
      configs:
        Release:
          CODE_SIGN_STYLE: Manual
          CODE_SIGN_IDENTITY: "Apple Distribution"
          PROVISIONING_PROFILE_SPECIFIER: "Pullyard by Vache"          # widget: "Pullyard by Vache Widget", share: "Pullyard by Vache Share"
          "CODE_SIGN_IDENTITY[sdk=iphonesimulator*]": "-"
          "PROVISIONING_PROFILE_SPECIFIER[sdk=iphonesimulator*]": ""
````

The build number in the snippet is only an example; the real value lives in `project.yml`.
