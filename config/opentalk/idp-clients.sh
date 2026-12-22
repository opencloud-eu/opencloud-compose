#!/bin/sh
# Registers the OpenTalk meeting app at the built-in IDP of OpenCloud: writes the client list of
# /opt/opentalk/idp-clients.yaml to idp.yaml in the OpenCloud config directory, which OpenCloud
# reads when it starts. Runs before OpenCloud on every start (opentalk/builtin-idp.yml).
#
# An idp.yaml that this script did not write is kept: add the client OtFrontend of
# config/opentalk/idp-clients.yaml to it yourself.
set -eu

TARGET=/etc/opencloud/idp.yaml
MARKER="# Written by opentalk-idp-clients"

log() { echo "[opentalk-idp-clients] $*"; }

if [ -e "$TARGET" ] && ! grep -q "^$MARKER" "$TARGET"; then
  log "keeping your own $TARGET; add the client OtFrontend of config/opentalk/idp-clients.yaml to it"
  exit 0
fi

{
  echo "$MARKER from config/opentalk/idp-clients.yaml. Changes here are overwritten:"
  echo "# edit that file instead, or remove this line to keep your changes."
  sed "s#{{OPENTALK_URL}}#$OPENTALK_URL#g" /opt/opentalk/idp-clients.yaml
} > "$TARGET.tmp"
chmod 0644 "$TARGET.tmp"
mv "$TARGET.tmp" "$TARGET"
log "registered OpenTalk ($OPENTALK_URL) in $TARGET"
