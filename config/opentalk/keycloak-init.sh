#!/bin/bash
# Registers OpenTalk in the openCloud realm of the Keycloak from idm/ldap-keycloak.yml.
#
# - OtFrontend: public client used by the OpenTalk meeting frontend
# - OtBackend:  confidential client of the OpenTalk controller; it introspects access tokens and
#               searches users for meeting invitations (realm-management view-users, query-users,
#               client scope kc-admin-api)
# - client scope "opentalk": puts OtBackend into the audience of access tokens and adds the
#   x_grp group claim. It is a default scope of OtFrontend.
# - user $OPENTALK_OPENCLOUD_USER: technical OpenCloud account that owns the shared folders of
#   meetings (role opencloudUser)
#
# Idempotent: runs on every start and only creates or updates what is needed.
set -euo pipefail

REALM=openCloud
KCADM=/opt/keycloak/bin/kcadm.sh
export KC_OPTS="${KC_OPTS:-} -Xms32m -Xmx128m"
CONFIG=/tmp/kcadm.config
kc() { "$KCADM" "$@" --config "$CONFIG"; }

echo "[opentalk-keycloak-init] waiting for Keycloak"
for i in $(seq 1 120); do
  if kc config credentials --server http://keycloak:8080 --realm master \
      --user "$KEYCLOAK_ADMIN" --password "$KEYCLOAK_ADMIN_PASSWORD" >/dev/null 2>&1; then
    break
  fi
  [ "$i" = 120 ] && { echo "[opentalk-keycloak-init] Keycloak not reachable"; exit 1; }
  sleep 5
done
until kc get "realms/$REALM" --fields realm >/dev/null 2>&1; do sleep 3; done

client_id_of() {
  kc get clients -r "$REALM" -q clientId="$1" -q exact=true --fields id --format csv --noquotes | head -n1
}

scope_id_of() {
  # the Keycloak image has no awk
  kc get client-scopes -r "$REALM" --fields id,name --format csv --noquotes | { grep -x "[^,]*,$1" || true; } | cut -d, -f1
}

ensure_scope_mapper() { # scope-id mapper-name json
  if ! kc get "client-scopes/$1/protocol-mappers/models" -r "$REALM" --fields name --format csv --noquotes | grep -qx "$2"; then
    echo "$3" | kc create "client-scopes/$1/protocol-mappers/models" -r "$REALM" -f -
  fi
}

# client scope "opentalk"
scope_id=$(scope_id_of opentalk)
if [ -z "$scope_id" ]; then
  echo "[opentalk-keycloak-init] creating client scope opentalk"
  scope_id=$(kc create client-scopes -r "$REALM" -i -f - <<'JSON'
{
  "name": "opentalk",
  "description": "Access to the OpenTalk API",
  "protocol": "openid-connect",
  "attributes": { "include.in.token.scope": "false", "display.on.consent.screen": "false" }
}
JSON
)
fi
ensure_scope_mapper "$scope_id" opentalk-controller-audience '{
  "name": "opentalk-controller-audience", "protocol": "openid-connect", "protocolMapper": "oidc-audience-mapper",
  "config": { "included.client.audience": "OtBackend", "access.token.claim": "true", "id.token.claim": "false",
              "introspection.token.claim": "true" } }'
ensure_scope_mapper "$scope_id" opentalk-groups '{
  "name": "opentalk-groups", "protocol": "openid-connect", "protocolMapper": "oidc-group-membership-mapper",
  "config": { "claim.name": "x_grp", "full.path": "true", "access.token.claim": "true", "id.token.claim": "true",
              "userinfo.token.claim": "true", "introspection.token.claim": "true" } }'

# OtBackend (controller)
backend_id=$(client_id_of OtBackend)
if [ -z "$backend_id" ]; then
  echo "[opentalk-keycloak-init] creating client OtBackend"
  backend_id=$(kc create clients -r "$REALM" -i -f - <<'JSON'
{
  "clientId": "OtBackend",
  "name": "OpenTalk Controller",
  "protocol": "openid-connect",
  "publicClient": false,
  "standardFlowEnabled": false,
  "directAccessGrantsEnabled": false,
  "serviceAccountsEnabled": true
}
JSON
)
fi
kc update "clients/$backend_id" -r "$REALM" -s "secret=$OPENTALK_KEYCLOAK_CLIENT_SECRET"
# Recent Keycloak versions only accept tokens for their admin API, which the user search uses, if
# they carry the built-in kc-admin-api scope (it also adds the admin API to the audience). The
# controller requests no scopes itself, so it must be a default scope of OtBackend.
admin_scope_id=$(scope_id_of kc-admin-api)
if [ -n "$admin_scope_id" ]; then
  kc update "clients/$backend_id/default-client-scopes/$admin_scope_id" -r "$REALM"
fi
kc add-roles -r "$REALM" --uusername service-account-otbackend --cclientid realm-management \
  --rolename view-users --rolename query-users

# OtFrontend (meeting web app)
frontend_json=$(cat <<JSON
{
  "clientId": "OtFrontend",
  "name": "OpenTalk",
  "protocol": "openid-connect",
  "publicClient": true,
  "standardFlowEnabled": true,
  "directAccessGrantsEnabled": false,
  "rootUrl": "$OPENTALK_URL",
  "baseUrl": "/dashboard",
  "redirectUris": ["$OPENTALK_URL/*"],
  "webOrigins": ["$OPENTALK_URL"],
  "attributes": {
    "pkce.code.challenge.method": "S256",
    "post.logout.redirect.uris": "$OPENTALK_URL/*",
    "backchannel.logout.url": "$OPENTALK_CONTROLLER_URL/v1/auth/logout",
    "backchannel.logout.session.required": "true"
  }
}
JSON
)
frontend_id=$(client_id_of OtFrontend)
if [ -z "$frontend_id" ]; then
  echo "[opentalk-keycloak-init] creating client OtFrontend"
  frontend_id=$(echo "$frontend_json" | kc create clients -r "$REALM" -i -f -)
else
  echo "$frontend_json" | kc update "clients/$frontend_id" -r "$REALM" -f -
fi

# the opentalk scope is a default scope of the OpenTalk frontend
kc update "clients/$frontend_id/default-client-scopes/$scope_id" -r "$REALM"

# Technical OpenCloud account of the OpenTalk controller. It owns the shared folders of meetings;
# opentalk-opencloud-init logs it in once and creates the app token the controller uses.
# It has no email address: the controller leaves users without one out of the user search, so
# nobody can invite the account to a meeting.
user_id=$(kc get users -r "$REALM" -q username="$OPENTALK_OPENCLOUD_USER" -q exact=true --fields id --format csv --noquotes | head -n1)
if [ -z "$user_id" ]; then
  echo "[opentalk-keycloak-init] creating user $OPENTALK_OPENCLOUD_USER"
  kc create users -r "$REALM" -f - <<JSON
{
  "username": "$OPENTALK_OPENCLOUD_USER",
  "enabled": true,
  "firstName": "OpenTalk",
  "lastName": "Meetings"
}
JSON
elif [ -n "$(kc get "users/$user_id" -r "$REALM" --fields email --format csv --noquotes)" ]; then
  kc update "users/$user_id" -r "$REALM" -s email=
fi
kc set-password -r "$REALM" --username "$OPENTALK_OPENCLOUD_USER" --new-password "$OPENTALK_OPENCLOUD_PASSWORD"
kc add-roles -r "$REALM" --uusername "$OPENTALK_OPENCLOUD_USER" --rolename opencloudUser

echo "[opentalk-keycloak-init] done"
