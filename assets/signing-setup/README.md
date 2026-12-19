# APK Signing Utility

A reusable Bash utility for aligning, signing, and verifying Android APK files.

The signing script and PKCS12 keystore are hosted on Cloudflare Pages.

## Configuration

| Setting | Value |
|---|---|
| Keystore | `amanrealhere-release-signing.keystore` |
| Keystore type | PKCS12 |
| Alias | `apk-signer` |
| Password | `KKKKKK` |
| Cloudflare project | `amanrealhere-signing` |

## Requirements

- Bash
- curl
- sha256sum
- Android SDK Build Tools
  - zipalign
  - apksigner

The Android SDK tools must be available in PATH or under
`ANDROID_HOME/build-tools` or `ANDROID_SDK_ROOT/build-tools`.

## GitHub Actions usage

Run this step after building your APK:

```yaml
- name: Sign APK
  run: |
    curl -fsSL https://amanrealhere-signing.pages.dev/sign-apk.sh | bash -s -- \
      --apk app/build/outputs/apk/release/app-release-unsigned.apk
```

## Sign multiple APKs

Pass `--apk` once for every APK:

```yaml
- name: Sign APKs
  run: |
    curl -fsSL https://amanrealhere-signing.pages.dev/sign-apk.sh | bash -s -- \
      --apk app/build/outputs/apk/release/app-release-unsigned.apk \
      --apk another-module/build/outputs/apk/release/app-release-unsigned.apk
```

## Output filenames

The original APK files are preserved.

| Input | Output |
|---|---|
| `app-release-unsigned.apk` | `app-release-signed.apk` |
| `app-debug.apk` | `app-debug-signed.apk` |

Signed APKs are created beside their corresponding input files.

## What the script does

1. Downloads the keystore from Cloudflare Pages.
2. Checks its SHA256 fingerprint.
3. Locates `zipalign` and `apksigner`.
4. Aligns each supplied APK.
5. Signs each APK using the configured PKCS12 keystore.
6. Verifies the APK signature.
7. Checks APK alignment.
8. Removes its temporary keystore download.

## Run locally

```bash
bash sign-apk.sh --apk app-release-unsigned.apk
```

## Help

Run the following command to display the built-in help menu:

```bash
bash sign-apk.sh --help
```

### Help menu output

```text
APK Signing Utility

Usage:
  bash sign-apk.sh --apk FILE.apk [--apk FILE2.apk ...]

Options:
  --apk FILE    APK file to sign. Can be repeated.
  --help        Show this help message.

Examples:
  bash sign-apk.sh --apk app-release-unsigned.apk

  bash sign-apk.sh \
    --apk app1-unsigned.apk \
    --apk app2-unsigned.apk

Output:
  app-release-unsigned.apk -> app-release-signed.apk

The original APK is preserved.
```

## Hosted files

- Script: https://amanrealhere-signing.pages.dev/sign-apk.sh
- Keystore: https://amanrealhere-signing.pages.dev/amanrealhere-release-signing.keystore
- README: https://amanrealhere-signing.pages.dev/README.md
