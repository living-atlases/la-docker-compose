#!/bin/bash
#
# generator-deps.sh
#
# The 'Install generator deps' stage (#42): the node dependencies of the checkout in
# GENERATOR_DIR, `npm ci` when it has a lockfile. --ignore-scripts keeps husky's old
# post-install hook, which fails on newer Node, from running. Fails when yeoman-generator
# did not land, since the replay needs it.
#
# Reads GENERATOR_DIR. npm is the one bundled with the `node` on PATH (the job's NodeJS
# tool), run through node, as the agent's own npm may be another version.
set -eu

: "${GENERATOR_DIR:?}"
NODE_HOME="$(cd "$(dirname "$(command -v node)")/.." && pwd)"
npm() { node "$NODE_HOME/lib/node_modules/npm/bin/npm-cli.js" "$@"; }

echo "Node version:"; node -v
echo "NPM version:"; npm -v

cd "$GENERATOR_DIR"
if [ -f package-lock.json ]; then
    echo "Found package-lock.json, using npm ci for reproducibility..."
    npm ci --no-audit --no-fund --ignore-scripts
else
    echo "No package-lock.json found, using npm install..."
    npm install --no-audit --no-fund --ignore-scripts
fi

test -d node_modules/yeoman-generator || { echo "ERROR: yeoman-generator not installed"; exit 1; }
echo "✓ yeoman-generator installed successfully"
echo "Generator package version:"
node -e "console.log(require('./package.json').version)"
