# APK Signing Utility

A reusable Bash utility for aligning, signing, and verifying Android APK files.

The signing script is hosted on Cloudflare Pages. The PKCS12 keystore is downloaded directly from the GitHub repository using its raw file URL.

## Configuration

| Setting | Value |
|---|---|
| Keystore | `amanrealhere-release-signing.keystore` |
| Keystore type | PKCS12 |
| Alias | `apk-signer` |
| Password | `KKKKKK` |
| Script hosting | Cloudflare Pages (`amanrealhere-signing`) |
| Keystore hosting | GitHub raw (`amanrealhere/web`, `main`) |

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

The preferred compact syntax prefixes each APK path with a single hyphen.
Each APK is a separate argument, so multiple APKs are supported:

```yaml
- name: Sign APK
  run: |
    curl -fsSL https://amanrealhere-signing.pages.dev/sign-apk.sh | bash -s -- \
      -app/build/outputs/apk/release/app-release-unsigned.apk \
      -another-module/build/outputs/apk/release/app-release-unsigned.apk
```

For a path containing spaces, quote the complete argument:

```bash
bash sign-apk.sh -"app release unsigned.apk"
```

The previous `--apk FILE` syntax remains supported for compatibility:

```bash
bash sign-apk.sh --apk app-release-unsigned.apk --apk another-app.apk
```

## Output filenames

The original APK files are preserved.

| Input | Output |
|---|---|
| `app-release-unsigned.apk` | `app-release-signed.apk` |
| `app-debug.apk` | `app-debug-signed.apk` |

Signed APKs are created beside their corresponding input files.

## What the script does

1. Downloads the keystore from the GitHub raw URL.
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

## Run locally

Preferred single APK:

```bash
bash sign-apk.sh -app-release-unsigned.apk
```

Preferred multiple APKs:

```bash
bash sign-apk.sh \
  -app1-unsigned.apk \
  -app2-unsigned.apk
```

Legacy syntax remains available:

```bash
bash sign-apk.sh --apk app-release-unsigned.apk
```

## Help

```bash
bash sign-apk.sh --help
```

### Help menu output

```text
APK Signing Utility

Usage:
  bash sign-apk.sh -FILE.apk [-FILE2.apk ...]
  bash sign-apk.sh --apk FILE.apk [--apk FILE2.apk ...]
  bash sign-apk.sh --help

Arguments:
  -FILE.apk     APK file to sign. Repeat for multiple APKs.
  --apk FILE    Legacy-compatible form. Can be repeated.
  --help, -h    Show this help message.

Preferred examples:
  bash sign-apk.sh -app-release-unsigned.apk

  bash sign-apk.sh \
    -app1-unsigned.apk \
    -app2-unsigned.apk

Legacy examples:
  bash sign-apk.sh --apk app-release-unsigned.apk

  bash sign-apk.sh \
    --apk app1-unsigned.apk \
    --apk app2-unsigned.apk

For paths containing spaces, quote the complete single-dash argument:
  bash sign-apk.sh -"app release unsigned.apk"

Output:
  app-release-unsigned.apk -> app-release-signed.apk

The original APK is preserved.

Verbose output:
  curl, sha256sum, zipalign, and apksigner diagnostics are displayed
  directly, including download, checksum, alignment, signing, and
  signature verification details.
EOF
}

# ============================================================
# ARGUMENTS
# ============================================================

APK_FILES=()

while [[ $# -gt 0 ]]; do
    case "$1" in
        --apk)
            if [[ $# -lt 2 || -z "${2:-}" ]]; then
                echo "ERROR: --apk requires a file path."
                exit 1
            fi
            APK_FILES+=("$2")
            shift 2
            ;;
        --help|-h)
            show_help
            exit 0
            ;;
        -*)
            # Preferred compact form: -path/to/file.apk
            APK_PATH="${1:1}"
            if [[ -z "$APK_PATH" ]]; then
                echo "ERROR: A single-dash argument must include an APK path."
                exit 1
            fi
            APK_FILES+=("$APK_PATH")
            shift
            ;;
        *)
            echo "ERROR: Unexpected argument: $1"
            echo "Use -FILE.apk or --apk FILE.apk."
            show_help
            exit 1
            ;;
    esac
done

if [[ ${#APK_FILES[@]} -eq 0 ]]; then
    echo "ERROR: No APK files provided."
    show_help
    exit 1
fi
```

## Hosted files

- Script: https://amanrealhere-signing.pages.dev/sign-apk.sh
- Keystore: https://raw.githubusercontent.com/amanrealhere/web/main/assets/signing-setup/amanrealhere-release-signing.keystore
- README: https://amanrealhere-signing.pages.dev/README.md
