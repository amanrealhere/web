#!/usr/bin/env bash
set -Eeuo pipefail

# ============================================================
# APK SIGNING CONFIGURATION
# ============================================================

KEYSTORE_NAME="amanrealhere-release-signing.keystore"
KEYSTORE_URL="https://raw.githubusercontent.com/amanrealhere/web/main/assets/signing-setup/amanrealhere-release-signing.keystore"

KEYSTORE_PASSWORD="KKKKKK"
KEY_ALIAS="apk-signer"
KEYSTORE_TYPE="PKCS12"

# SHA256 fingerprint of the hosted keystore
EXPECTED_SHA256="287db2cd4867ab9d0afb91d21c70934d4d19842859cf4f3075f99a2f1df68dae"

# ============================================================
# HELP
# ============================================================

show_help() {
    cat <<'EOF'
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

# ============================================================
# FIND ANDROID SDK TOOLS
# ============================================================

find_tool() {
    local tool="$1"
    local found
    local root

    if command -v "$tool" >/dev/null 2>&1; then
        command -v "$tool"
        return 0
    fi

    for root in "${ANDROID_HOME:-}" "${ANDROID_SDK_ROOT:-}"; do
        [[ -n "$root" && -d "$root/build-tools" ]] || continue

        found="$(
            find "$root/build-tools" \
                -mindepth 2 -maxdepth 2 \
                -type f -name "$tool" -print 2>/dev/null |
            sort -V | tail -n 1
        )"

        if [[ -n "$found" && -x "$found" ]]; then
            echo "$found"
            return 0
        fi
    done

    return 1
}

for command_name in curl sha256sum mktemp; do
    if ! command -v "$command_name" >/dev/null 2>&1; then
        echo "ERROR: Required command not found: $command_name"
        exit 1
    fi
done

ZIPALIGN="$(find_tool zipalign)" || {
    echo "ERROR: zipalign not found."
    echo "Install Android SDK Build Tools or add zipalign to PATH."
    exit 1
}

APKSIGNER="$(find_tool apksigner)" || {
    echo "ERROR: apksigner not found."
    echo "Install Android SDK Build Tools or add apksigner to PATH."
    exit 1
}

echo "============================================================"
echo "ANDROID BUILD TOOLS"
echo "============================================================"
echo "apksigner: $APKSIGNER"
"$APKSIGNER" version
echo
echo "zipalign:  $ZIPALIGN"
echo "============================================================"

# ============================================================
# DOWNLOAD KEYSTORE TO TEMPORARY DIRECTORY
# ============================================================

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/apk-signing.XXXXXX")"

cleanup() {
    rm -rf "$WORK_DIR"
}

trap cleanup EXIT

KEYSTORE="$WORK_DIR/$KEYSTORE_NAME"

echo
echo "============================================================"
echo "DOWNLOADING SIGNING KEYSTORE"
echo "============================================================"
echo "URL: $KEYSTORE_URL"

# Verbose curl output is intentionally left visible in the workflow log.
curl --verbose --fail --location --show-error --retry 3 \
    "$KEYSTORE_URL" \
    --output "$KEYSTORE"

echo
echo "Verifying downloaded keystore SHA-256..."
sha256sum "$KEYSTORE"

ACTUAL_SHA256="$(sha256sum "$KEYSTORE" | awk '{print $1}')"

if [[ "$ACTUAL_SHA256" != "$EXPECTED_SHA256" ]]; then
    echo "ERROR: Downloaded keystore SHA256 does not match."
    echo "Expected: $EXPECTED_SHA256"
    echo "Actual:   $ACTUAL_SHA256"
    exit 1
fi

echo "Keystore downloaded and verified."

# ============================================================
# SIGN APK FILES
# ============================================================

SUCCESS_COUNT=0
FAIL_COUNT=0
INDEX=0

for APK in "${APK_FILES[@]}"; do
    INDEX=$((INDEX + 1))

    echo
    echo "============================================================"
    echo "Processing APK $INDEX: $APK"
    echo "============================================================"

    if [[ ! -f "$APK" ]]; then
        echo "ERROR: APK file not found: $APK"
        FAIL_COUNT=$((FAIL_COUNT + 1))
        continue
    fi

    if [[ "${APK,,}" != *.apk ]]; then
        echo "ERROR: File does not have an .apk extension: $APK"
        FAIL_COUNT=$((FAIL_COUNT + 1))
        continue
    fi

    APK_DIR="$(dirname "$APK")"
    APK_NAME="$(basename "$APK")"

    if [[ "$APK_NAME" == *-unsigned.apk ]]; then
        OUTPUT_NAME="${APK_NAME%-unsigned.apk}-signed.apk"
    else
        OUTPUT_NAME="${APK_NAME%.apk}-signed.apk"
    fi

    OUTPUT="$APK_DIR/$OUTPUT_NAME"
    ALIGNED="$WORK_DIR/aligned-$INDEX.apk"

    echo
    echo ">>> zipalign: aligning APK"
    # -v prints zipalign's original per-entry alignment output.
    if ! "$ZIPALIGN" -v -f -p 4 "$APK" "$ALIGNED"; then
        echo "ERROR: zipalign failed."
        FAIL_COUNT=$((FAIL_COUNT + 1))
        continue
    fi

    echo
    echo ">>> apksigner: signing APK"
    rm -f "$OUTPUT"

    # --verbose prints apksigner's signing diagnostics directly.
    if ! "$APKSIGNER" sign --verbose \
        --ks "$KEYSTORE" \
        --ks-type "$KEYSTORE_TYPE" \
        --ks-key-alias "$KEY_ALIAS" \
        --ks-pass "pass:$KEYSTORE_PASSWORD" \
        --key-pass "pass:$KEYSTORE_PASSWORD" \
        --out "$OUTPUT" \
        "$ALIGNED"; then

        echo "ERROR: APK signing failed."
        rm -f "$OUTPUT"
        FAIL_COUNT=$((FAIL_COUNT + 1))
        continue
    fi

    echo
    echo ">>> apksigner: verifying signature"
    if ! "$APKSIGNER" verify --verbose "$OUTPUT"; then
        echo "ERROR: Signature verification failed."
        rm -f "$OUTPUT"
        FAIL_COUNT=$((FAIL_COUNT + 1))
        continue
    fi

    echo
    echo ">>> zipalign: checking APK alignment"
    if ! "$ZIPALIGN" -c -v 4 "$OUTPUT"; then
        echo "ERROR: Alignment verification failed."
        rm -f "$OUTPUT"
        FAIL_COUNT=$((FAIL_COUNT + 1))
        continue
    fi

    echo
    echo "SUCCESS: $OUTPUT"
    SUCCESS_COUNT=$((SUCCESS_COUNT + 1))
done

# ============================================================
# SUMMARY
# ============================================================

echo
echo "============================================================"
echo "SIGNING SUMMARY"
echo "============================================================"
echo "Successful: $SUCCESS_COUNT"
echo "Failed:     $FAIL_COUNT"
echo "============================================================"

if [[ "$FAIL_COUNT" -gt 0 ]]; then
    exit 1
fi

echo "All APKs signed and verified successfully!"
