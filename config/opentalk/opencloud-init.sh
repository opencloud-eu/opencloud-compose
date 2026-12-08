#!/bin/sh
# Gives the OpenTalk controller access to OpenCloud, where it creates the shared folders of meetings.
#
# Logs the technical user in once, so OpenCloud assigns its role and creates its personal space,
# then creates an OpenCloud app token for it and writes it to $TOKEN_FILE. The controller
# authenticates with that token instead of the password.
#
# OPENTALK_IDP says how users log in:
# - keycloak: password grant at $OIDC_ISSUER; keycloak-init.sh creates the technical user.
# - builtin:  the sign-in API of the built-in IDP of OpenCloud, which has no password grant. If the
#             technical user cannot log in, it is created (or its password set) by the admin
#             account $OPENTALK_OPENCLOUD_ADMIN_USER.
#
# Runs on every start and keeps a token that still works.
set -eu

TOKEN_FILE=/run/opentalk/opencloud-app-token
USER_NAME="$OPENTALK_OPENCLOUD_USER"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
umask 077

log() { echo "[opentalk-opencloud-init] $*"; }
# prints the HTTP status of a request, 000 if it failed
status() { curl -sS --max-time 30 -o /dev/null -w '%{http_code}' "$@" 2>/dev/null || true; }

log "waiting for OpenCloud at $OC_URL"
i=0
until [ "$(status "$OC_URL/status.php")" = 200 ]; do
  i=$((i + 1))
  [ "$i" -ge 120 ] && { log "OpenCloud not reachable"; exit 1; }
  sleep 5
done

# credentials go into header files, so they stay off the command line; app tokens contain spaces
token_works() {
  [ -s "$TOKEN_FILE" ] || return 1
  printf 'Authorization: Basic %s\n' "$(printf '%s:%s' "$USER_NAME" "$(cat "$TOKEN_FILE")" | base64 | tr -d '\n')" \
    > "$TMP/basic-header"
  [ "$(status -H "@$TMP/basic-header" "$OC_URL/graph/v1.0/me/drive")" = 200 ]
}

if token_works; then
  log "app token of $USER_NAME is valid"
  exit 0
fi

json_string() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'; }
access_token_of() { sed -n 's/.*"access_token": *"\([^"]*\)".*/\1/p' "$1"; }

# login <user> <password>: writes the access token of the user to $TMP/token.json
keycloak_login() {
  printf '%s' "$2" > "$TMP/password"
  curl -sS --fail-with-body --max-time 30 "$OIDC_ISSUER/protocol/openid-connect/token" \
    --data-urlencode grant_type=password \
    --data-urlencode "client_id=$OIDC_CLIENT_ID" \
    --data-urlencode "scope=openid profile email" \
    --data-urlencode "username=$1" \
    --data-urlencode "password@$TMP/password" > "$TMP/token.json" \
    || { log "login of $1 failed: $(cat "$TMP/token.json")"; return 1; }
}

# signs in like the login page of OpenCloud does, then gets a token for OpenCloud Web
builtin_login() {
  redirect="$OC_URL/oidc-callback.html"
  printf '{"params":["%s","%s","1"],"hello":{"scope":"openid profile email","client_id":"%s","redirect_uri":"%s","flow":"oidc"}}' \
    "$(json_string "$1")" "$(json_string "$2")" "$OIDC_CLIENT_ID" "$redirect" > "$TMP/logon.json"
  rm -f "$TMP/cookies"
  code=$(status -c "$TMP/cookies" -X POST "$OC_URL/signin/v1/identifier/_/logon" \
    -H 'Content-Type: application/json' -H 'Kopano-Konnect-XSRF: 1' \
    -H "Referer: $OC_URL/signin/v1/identifier" -H "Origin: $OC_URL" --data-binary "@$TMP/logon.json")
  [ "$code" = 200 ] || { log "login of $1 failed (HTTP $code)"; return 1; }
  location=$(curl -sS --max-time 30 -b "$TMP/cookies" -o /dev/null -w '%{redirect_url}' -G \
    "$OC_URL/signin/v1/identifier/_/authorize" --data-urlencode "client_id=$OIDC_CLIENT_ID" \
    --data-urlencode "redirect_uri=$redirect" --data-urlencode response_type=code \
    --data-urlencode "scope=openid profile email" --data-urlencode prompt=none --data-urlencode state=init)
  auth_code=$(printf '%s' "$location" | sed -n 's/.*[?&]code=\([^&]*\).*/\1/p')
  [ -n "$auth_code" ] || { log "login of $1 failed: no authorization code"; return 1; }
  curl -sS --fail-with-body --max-time 30 -X POST "$OC_URL/konnect/v1/token" \
    --data-urlencode grant_type=authorization_code --data-urlencode "code=$auth_code" \
    --data-urlencode "redirect_uri=$redirect" --data-urlencode "client_id=$OIDC_CLIENT_ID" > "$TMP/token.json" \
    || { log "token request of $1 failed: $(cat "$TMP/token.json")"; return 1; }
}

login() {
  case "${OPENTALK_IDP:-keycloak}" in
    builtin) builtin_login "$@" ;;
    *) keycloak_login "$@" ;;
  esac || return 1
  access_token=$(access_token_of "$TMP/token.json")
  [ -n "$access_token" ] || { log "login of $1 returned no access token"; return 1; }
  printf 'Authorization: Bearer %s\n' "$access_token" > "$TMP/auth-header"
}

# built-in IDP: the admin creates the technical user, or sets its password if it exists
ensure_builtin_user() {
  [ -n "${OPENTALK_OPENCLOUD_ADMIN_PASSWORD:-}" ] \
    || { log "set OPENTALK_OPENCLOUD_ADMIN_PASSWORD, or create the user $USER_NAME in OpenCloud"; return 1; }
  login "$OPENTALK_OPENCLOUD_ADMIN_USER" "$OPENTALK_OPENCLOUD_ADMIN_PASSWORD" || return 1
  password=$(json_string "$OPENTALK_OPENCLOUD_PASSWORD")
  # no email address: nobody can invite the account to a meeting
  printf '{"onPremisesSamAccountName":"%s","displayName":"OpenTalk Meetings","passwordProfile":{"password":"%s"}}' \
    "$(json_string "$USER_NAME")" "$password" > "$TMP/user.json"
  code=$(status -X POST -H "@$TMP/auth-header" -H 'Content-Type: application/json' \
    --data-binary "@$TMP/user.json" "$OC_URL/graph/v1.0/users")
  case "$code" in
    201) log "created user $USER_NAME" ;;
    409)
      printf '{"passwordProfile":{"password":"%s"}}' "$password" > "$TMP/user.json"
      code=$(status -X PATCH -H "@$TMP/auth-header" -H 'Content-Type: application/json' \
        --data-binary "@$TMP/user.json" "$OC_URL/graph/v1.0/users/$USER_NAME")
      [ "$code" = 200 ] || { log "setting the password of $USER_NAME failed (HTTP $code)"; return 1; }
      log "set the password of $USER_NAME" ;;
    *) log "creating user $USER_NAME failed (HTTP $code)"; return 1 ;;
  esac
}

log "logging in $USER_NAME"
if ! login "$USER_NAME" "$OPENTALK_OPENCLOUD_PASSWORD"; then
  [ "${OPENTALK_IDP:-keycloak}" = builtin ] && ensure_builtin_user || exit 1
  login "$USER_NAME" "$OPENTALK_OPENCLOUD_PASSWORD" || exit 1
fi

# the first request assigns the role and creates the personal space
code=$(status -H "@$TMP/auth-header" "$OC_URL/graph/v1.0/me/drive")
[ "$code" = 200 ] || { log "personal space of $USER_NAME not available (HTTP $code)"; exit 1; }

log "creating app token for $USER_NAME"
curl -sS --fail-with-body --max-time 30 -X POST -H "@$TMP/auth-header" \
  "$OC_URL/auth-app/tokens?expiry=$OPENTALK_OPENCLOUD_TOKEN_EXPIRY&label=OpenTalk%20controller" > "$TMP/token.json" \
  || { log "creating the app token failed: $(cat "$TMP/token.json")"; exit 1; }
sed -n 's/.*"token":"\([^"]*\)".*/\1/p' "$TMP/token.json" > "$TMP/token"
[ -s "$TMP/token" ] || { log "no app token in the response"; exit 1; }

# the controller runs as 1000:1000
mv "$TMP/token" "$TOKEN_FILE"
chown "${OPENTALK_CONTROLLER_UID_GID:-1000:1000}" "$TOKEN_FILE"
chmod 0400 "$TOKEN_FILE"
token_works || { log "the new app token does not work"; exit 1; }
log "app token of $USER_NAME stored"
