#!/data/data/com.termux/files/usr/bin/bash
# One-command launcher: Python MCP server + ngrok HTTPS tunnel.
set -Eeuo pipefail
cd "$(dirname "$0")"

CONFIG_DIR="$HOME/.config/termuxgpt"
SERVER_CONFIG="$CONFIG_DIR/server.env"
NGROK_CONFIG="$CONFIG_DIR/ngrok.env"
NGROK_NODE_PREFIX="$HOME/.local/share/termuxgpt/ngrok-node"
NGROK_MODULE="$NGROK_NODE_PREFIX/node_modules/@ngrok/ngrok"

die() { echo "TermuxGPT: $*" >&2; exit 1; }

[ -f "$SERVER_CONFIG" ] || die "Missing $SERVER_CONFIG. Run: bash install.sh"
[ -f "$NGROK_CONFIG" ] || die "Missing $NGROK_CONFIG. Save your ngrok token there first."

# Load only the non-secret MCP server settings before launching Python.
set -a
# shellcheck disable=SC1090
source "$SERVER_CONFIG"
set +a

: "${TERMGPT_HOST:=127.0.0.1}"
: "${TERMGPT_PORT:=8000}"
: "${TERMGPT_MCP_PATH:?TERMGPT_MCP_PATH is missing from server.env}"

[ -x .venv/bin/python ] || die "Python environment missing. Run: bash install.sh"
command -v node >/dev/null 2>&1 || {
  echo "Installing Node.js..."
  pkg install -y nodejs
}
command -v npm >/dev/null 2>&1 || die "npm was not found. Try: pkg install nodejs"

# Install the official ngrok SDK once, outside the Git checkout.
export TERMUXGPT_NGROK_MODULE="$NGROK_MODULE"
if ! node -e 'require(process.env.TERMUXGPT_NGROK_MODULE)' >/dev/null 2>&1; then
  echo "Installing or repairing the official ngrok Node.js SDK for Android..."
  mkdir -p "$NGROK_NODE_PREFIX"
  npm install --prefix "$NGROK_NODE_PREFIX" --no-audit --no-fund @ngrok/ngrok@1.8.1
fi
node -e 'require(process.env.TERMUXGPT_NGROK_MODULE)' >/dev/null 2>&1 ||
  die "The ngrok SDK could not load on this Android/Node.js installation."

SERVER_PID=""
cleanup() {
  if [ -n "$SERVER_PID" ] && kill -0 "$SERVER_PID" 2>/dev/null; then
    echo
    echo "Stopping the local MCP server..."
    kill "$SERVER_PID" 2>/dev/null || true
    wait "$SERVER_PID" 2>/dev/null || true
  fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

echo
echo "Starting the TermuxGPT MCP server..."
echo "Tool calls and the exact JSON results returned to the AI will appear in this terminal."
.venv/bin/python server.py &
SERVER_PID=$!

# Wait until the local MCP HTTP listener accepts TCP connections.
READY=0
for _ in {1..30}; do
  if ! kill -0 "$SERVER_PID" 2>/dev/null; then
    wait "$SERVER_PID" || true
    die "MCP server exited before becoming ready. See the error above."
  fi
  if (echo >"/dev/tcp/$TERMGPT_HOST/$TERMGPT_PORT") >/dev/null 2>&1; then
    READY=1
    break
  fi
  sleep 1
done
[ "$READY" -eq 1 ] || die "MCP server did not start listening on $TERMGPT_HOST:$TERMGPT_PORT."

# Load the ngrok secret only after the MCP server has started. This keeps the
# authtoken out of the environment inherited by AI-requested Bash commands.
set +x
set -a
# shellcheck disable=SC1090
source "$NGROK_CONFIG"
set +a
[ -n "${NGROK_AUTHTOKEN:-}" ] || die "NGROK_AUTHTOKEN is empty in $NGROK_CONFIG"
export NGROK_AUTHTOKEN

echo
echo "Starting ngrok using your account-assigned free development domain..."
echo "The domain is stable across restarts. Keep this session open."
# Keep Node's stdin attached to the interactive terminal. Feeding the JavaScript
# through a heredoc directly to node closes stdin at EOF and can make the process
# exit immediately after printing the URL. Pass source via -e instead.
node -e "$(cat <<'NODE'
const ngrok = require(process.env.TERMUXGPT_NGROK_MODULE);

(async () => {
  let listener;
  try {
    const host = process.env.TERMGPT_HOST || "127.0.0.1";
    const port = process.env.TERMGPT_PORT || "8000";
    const options = {
      addr: `${host}:${port}`,
      authtoken_from_env: true,
    };
    // On the free plan, omitting domain uses the account's assigned dev domain.
    if (process.env.NGROK_DOMAIN) options.domain = process.env.NGROK_DOMAIN;

    listener = await ngrok.forward(options);
    const publicBase = listener.url().replace(/\/+$/, "");
    const mcpUrl = publicBase + process.env.TERMGPT_MCP_PATH;

    console.log("");
    console.log("==============================================================");
    console.log("TermuxGPT is online through ngrok.");
    console.log("Stable public domain: " + publicBase);
    console.log("Complete MCP connector URL (keep private):");
    console.log(mcpUrl);
    console.log("==============================================================");
    console.log("Waiting for ChatGPT tool calls. Press Ctrl+C to stop both services.");

    const shutdown = async (signal) => {
      console.log("\nReceived " + signal + "; closing ngrok...");
      try {
        if (listener) await listener.close();
        else await ngrok.disconnect();
      } catch (error) {
        console.error("ngrok shutdown warning: " + error.message);
      }
      process.exit(0);
    };
    process.once("SIGINT", () => shutdown("SIGINT"));
    process.once("SIGTERM", () => shutdown("SIGTERM"));
    process.stdin.resume();
  } catch (error) {
    console.error("Could not start ngrok: " + (error && error.stack ? error.stack : error));
    try { await ngrok.disconnect(); } catch (_) {}
    process.exitCode = 1;
  }
})();
NODE
)"
