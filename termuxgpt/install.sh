#!/data/data/com.termux/files/usr/bin/bash
set -euo pipefail

cd "$(dirname "$0")"

if [ -z "${PREFIX:-}" ] || [ ! -d "$PREFIX" ]; then
  echo "Please run this installer inside the Termux app."
  exit 1
fi

pkg update -y
# These native Termux builds avoid pip trying to compile Rust extensions on Android.
pkg install -y python git bash python-rpds-py python-cryptography

python - <<'PY'
import sys
if sys.version_info < (3, 10):
    raise SystemExit("Termux Python 3.10 or newer is required.")
print("Python", sys.version.split()[0], "OK")
PY

# Recreate the venv so it can see Termux's prebuilt native Python packages.
if [ -d .venv ]; then
  rm -rf .venv
fi
python -m venv --system-site-packages .venv

# -vv enables detailed pip logs. TUR publishes Android wheels, including
# pydantic-core 2.41.5 for Termux Python 3.14; requirements pin that version.
.venv/bin/python -m pip -vv install --upgrade pip
.venv/bin/python -m pip -vv install \
  --extra-index-url https://termux-user-repository.github.io/pypi/ \
  -r requirements.txt

CONFIG_DIR="$HOME/.config/termuxgpt"
CONFIG_FILE="$CONFIG_DIR/server.env"
mkdir -p "$CONFIG_DIR"

if [ ! -f "$CONFIG_FILE" ]; then
  SECRET="$(python -c 'import secrets; print(secrets.token_urlsafe(32))')"
  printf 'TERMGPT_MCP_PATH=/s/%s/mcp\nTERMGPT_HOST=127.0.0.1\nTERMGPT_PORT=8000\n' "$SECRET" > "$CONFIG_FILE"
  chmod 600 "$CONFIG_FILE"
fi

echo
echo "TermuxGPT is installed."
echo "Private endpoint path saved in: $CONFIG_FILE"
echo "Your MCP path:"
grep '^TERMGPT_MCP_PATH=' "$CONFIG_FILE"
echo "Next: run: bash run-server.sh"
