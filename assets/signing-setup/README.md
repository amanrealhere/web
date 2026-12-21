# APK Signing Utility & Workflow Log Collector

Two reusable Bash utilities hosted by Render:

- **APK Signing Utility** — aligns, signs, and verifies one or more APK files.
- **Workflow Log Collector** — collects GitHub Actions workflow/job/step logs and publishes verbose and essential reports to a GitHub Release.

## Hosted downloads

| File | Download |
|---|---|
| APK signing script | https://amanrealhere-signing.onrender.com/sign-apk.sh |
| Workflow log collector | https://amanrealhere-signing.onrender.com/workflow-log-collector.sh |
| Signing keystore | https://amanrealhere-signing.onrender.com/amanrealhere-release-signing.keystore |
| This README | https://amanrealhere-signing.onrender.com/README.md |

Download either script with curl:

```bash
curl -fsSL https://amanrealhere-signing.onrender.com/sign-apk.sh -o sign-apk.sh
curl -fsSL https://amanrealhere-signing.onrender.com/workflow-log-collector.sh -o workflow-log-collector.sh
```

## APK Signing Utility

### Configuration

| Setting | Value |
|---|---|
| Keystore file | `amanrealhere-release-signing.keystore` |
| Keystore type | PKCS12 |
| Key alias | `apk-signer` |
| Keystore URL | Render URL listed above |
| Integrity check | SHA-256 |

The script downloads the keystore to a temporary directory, verifies its SHA-256 fingerprint, and removes the temporary copy on exit.

### Requirements

- Bash
- `curl`, `sha256sum`, `mktemp`
- Android SDK Build Tools: `zipalign` and `apksigner`

The Android SDK tools must be available in `PATH` or under `ANDROID_HOME/build-tools` or `ANDROID_SDK_ROOT/build-tools`.

### Usage

Preferred compact syntax: prefix each APK path with one hyphen. By default, the signed APK replaces the input at the exact same path and keeps the same filename:

```bash
bash sign-apk.sh -app/build/outputs/apk/release/app-release-unsigned.apk
```

To preserve the original APK, add the standalone `-p` flag. This creates a separate file by appending `-signed` immediately before the `.apk` extension:

```bash
bash sign-apk.sh -p -app/build/outputs/apk/release/app-release-unsigned.apk
```

Multiple APKs (the selected behavior applies to every input):

```bash
bash sign-apk.sh -p \
  -app1-unsigned.apk \
  -app2-unsigned.apk
```

For paths containing spaces, quote the complete argument:

```bash
bash sign-apk.sh -"app release unsigned.apk"
```

The legacy `--apk FILE` syntax is also supported. It uses the same default replacement behavior. Add `-p` to preserve the originals:

```bash
bash sign-apk.sh --apk app-release-unsigned.apk --apk another-app.apk
bash sign-apk.sh -p --apk app-release-unsigned.apk
```

### GitHub Actions example

Default behavior replaces each input APK after signing and verification:

```yaml
- name: Sign APK
  run: |
    curl -fsSL https://amanrealhere-signing.onrender.com/sign-apk.sh | bash -s -- \
      -app/build/outputs/apk/release/app-release-unsigned.apk
```

Add `-p` after `--` to preserve the input and create a separate `-signed.apk` file.

### Output

By default, each signed APK replaces its input at the exact same path and keeps the exact same filename. Use `-p` to preserve the original and create a separate output by appending `-signed` immediately before the extension:

| Mode | Input | Result |
|---|---|---|
| Default | `app-release-unsigned.apk` | Signed APK replaces `app-release-unsigned.apk` |
| With `-p` | `app-release-unsigned.apk` | `app-release-unsigned-signed.apk` |
| With `-p` | `app-debug.apk` | `app-debug-signed.apk` |

The script aligns each APK, signs it to a temporary file, verifies its signature, checks alignment, and only then writes the final output. If signing or verification fails, the original input is left untouched.

Help:

```bash
bash sign-apk.sh --help
```

## Workflow Log Collector

### Requirements

- Bash
- `curl`, `jq`, `grep`, `sed`, `awk`, and standard core utilities
- GitHub Actions environment variables `GITHUB_REPOSITORY` and `GITHUB_RUN_ID`
- `GH_TOKEN` or `GITHUB_TOKEN` with **Actions: read** and **Contents: write** permissions

### Usage

Collect logs and publish reports to the release tagged with the workflow run ID:

```bash
bash workflow-log-collector.sh
```

Publish to a specified existing release tag (if it does not exist, the collector falls back to the run-ID tag and records that fallback in the release notes):

```bash
bash workflow-log-collector.sh --tag app-v1.2.0
```

The shorthand form is also supported:

```bash
bash workflow-log-collector.sh -app-v1.2.0
```

Optionally write the verbose report to a chosen local file:

```bash
bash workflow-log-collector.sh --output ./workflow-logs.log
```

Help:

```bash
bash workflow-log-collector.sh --help
```

### Reports and behavior

The collector publishes two report assets to the selected GitHub Release:

- **Verbose report:** collector output, HTTP diagnostics, response headers/bodies, and downloaded workflow logs.
- **Essential report:** run/job/step metadata, downloaded workflow logs, and the collection summary.

All timestamps are displayed in India Standard Time (IST). Every job in the workflow-run attempt is listed and numbered, including the collector job. The collector does not retrieve its own log while it is running; its complete final log is available after the job finishes. Other jobs' completed step logs are collected in step-number order.

Optional environment variables and retry settings are documented in the script's `--help` output.

## Hosting and updates

The files are served from the Render Static Site:

https://amanrealhere-signing.onrender.com

Automatic deployments are disabled. After pushing changes to the repository's `main` branch, manually deploy the latest commit:

```bash
~/render deploys create srv-dckfgj3ncjis73csn8k0 --clear-cache --wait --confirm
```

