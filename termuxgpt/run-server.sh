#!/data/data/com.termux/files/usr/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
CONFIG_FILE="$HOME/.config/termuxgpt/server.env"
if [ ! -f "$CONFIG_FILE" ]; then
  echo "Configuration not found. Run: bash install.sh"
  exit 1
fi
# Export the settings so server.py can read them from its environment.
set -a
# shellcheck disable=SC1090
source "$CONFIG_FILE"
set +a
exec .venv/bin/python server.py
