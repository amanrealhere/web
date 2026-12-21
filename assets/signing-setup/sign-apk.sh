#!/usr/bin/env bash
set -Eeuo pipefail

# ============================================================
# APK SIGNING CONFIGURATION
# ============================================================

KEYSTORE_NAME="amanrealhere-release-signing.keystore"
KEYSTORE_URL="https://amanrealhere-signing.onrender.com/amanrealhere-release-signing.keystore"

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
  bash sign-apk.sh [-p] -FILE.apk [-FILE2.apk ...]
  bash sign-apk.sh [-p] --apk FILE.apk [--apk FILE2.apk ...]
  bash sign-apk.sh --help

Arguments:
  -FILE.apk     APK file to sign. Repeat for multiple APKs.
  -p            Preserve the input APK and write a separate *-signed.apk file.
  --apk FILE    Legacy-compatible form. Can be repeated.
  --help, -h    Show this help message.

Default output replaces the input APK at the exact same path.
With -p, the output is always named by appending -signed before .apk.

Preferred examples (replace the input APK):
  bash sign-apk.sh -app-release-unsigned.apk

Preserve the input and create a separate signed file:
  bash sign-apk.sh -p -app-release-unsigned.apk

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
  Default: app-release-unsigned.apk is replaced by the signed APK.
  With -p: app-release-unsigned.apk -> app-release-unsigned-signed.apk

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
PRESERVE_INPUT=false

while [[ $# -gt 0 ]]; do
    case "$1" in
        -p)
            PRESERVE_INPUT=true
            shift
            ;;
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

    if [[ "$PRESERVE_INPUT" == true ]]; then
        OUTPUT="$APK_DIR/${APK_NAME%.apk}-signed.apk"
    else
        OUTPUT="$APK"
    fi

    ALIGNED="$WORK_DIR/aligned-$INDEX.apk"
    SIGNED_TEMP="$WORK_DIR/signed-$INDEX.apk"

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
    # Sign to a temporary file first so the input is not replaced unless
    # signing, signature verification, and alignment checks all succeed.
    if ! "$APKSIGNER" sign --verbose \
        --ks "$KEYSTORE" \
        --ks-type "$KEYSTORE_TYPE" \
        --ks-key-alias "$KEY_ALIAS" \
        --ks-pass "pass:$KEYSTORE_PASSWORD" \
        --key-pass "pass:$KEYSTORE_PASSWORD" \
        --out "$SIGNED_TEMP" \
        "$ALIGNED"; then

        echo "ERROR: APK signing failed."
        rm -f "$SIGNED_TEMP"
        FAIL_COUNT=$((FAIL_COUNT + 1))
        continue
    fi

    echo
    echo ">>> apksigner: verifying signature"
    if ! "$APKSIGNER" verify --verbose "$SIGNED_TEMP"; then
        echo "ERROR: Signature verification failed."
        rm -f "$SIGNED_TEMP"
        FAIL_COUNT=$((FAIL_COUNT + 1))
        continue
    fi

    echo
    echo ">>> zipalign: checking APK alignment"
    if ! "$ZIPALIGN" -c -v 4 "$SIGNED_TEMP"; then
        echo "ERROR: Alignment verification failed."
        rm -f "$SIGNED_TEMP"
        FAIL_COUNT=$((FAIL_COUNT + 1))
        continue
    fi

    if ! mv -f "$SIGNED_TEMP" "$OUTPUT"; then
        echo "ERROR: Could not write signed APK to: $OUTPUT"
        rm -f "$SIGNED_TEMP"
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
