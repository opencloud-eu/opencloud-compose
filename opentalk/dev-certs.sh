#!/bin/sh
# Creates a local certificate authority and a wildcard certificate for local testing of the
# OpenTalk module, then configures Traefik to use it. Run from the repository root:
#
#   sh opentalk/dev-certs.sh [domain]          # domain defaults to opencloud.test
#
# Then set TRAEFIK_SERVICES_TLS_CONFIG="tls=true" and add opentalk/dev-ca.yml to COMPOSE_FILE,
# so the OpenTalk controller trusts the certificate when it talks to Keycloak and OpenCloud.
# Import certs/dev-ca.crt into your browser to get rid of certificate warnings.
# Not for production: use Let's Encrypt or your own certificates there.
set -eu

DOMAIN="${1:-opencloud.test}"
CERTS=certs
DYNAMIC=config/traefik/dynamic

[ -f docker-compose.yml ] || { echo "run this from the opencloud-compose directory"; exit 1; }
mkdir -p "$CERTS" "$DYNAMIC"

if [ ! -f "$CERTS/dev-ca.key" ]; then
  openssl req -x509 -newkey rsa:4096 -nodes -sha256 -days 3650 \
    -keyout "$CERTS/dev-ca.key" -out "$CERTS/dev-ca.crt" \
    -subj "/CN=OpenCloud OpenTalk Dev CA" \
    -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign"
fi

openssl req -newkey rsa:2048 -nodes -sha256 \
  -keyout "$CERTS/$DOMAIN.key" -out "$CERTS/$DOMAIN.csr" -subj "/CN=*.$DOMAIN"
printf 'subjectAltName=DNS:*.%s,DNS:%s\nbasicConstraints=CA:FALSE\nkeyUsage=digitalSignature,keyEncipherment\nextendedKeyUsage=serverAuth\n' \
  "$DOMAIN" "$DOMAIN" > "$CERTS/$DOMAIN.ext"
openssl x509 -req -in "$CERTS/$DOMAIN.csr" -CA "$CERTS/dev-ca.crt" -CAkey "$CERTS/dev-ca.key" \
  -CAcreateserial -days 825 -sha256 -extfile "$CERTS/$DOMAIN.ext" -out "$CERTS/$DOMAIN.crt"
rm -f "$CERTS/$DOMAIN.csr" "$CERTS/$DOMAIN.ext"

cat > "$DYNAMIC/certs.yml" <<EOF
tls:
  certificates:
    - certFile: /certs/$DOMAIN.crt
      keyFile: /certs/$DOMAIN.key
      stores:
        - default
  stores:
    default:
      defaultCertificate:
        certFile: /certs/$DOMAIN.crt
        keyFile: /certs/$DOMAIN.key
EOF

# CA bundle for containers: public CAs plus the dev CA
for bundle in /etc/ssl/certs/ca-certificates.crt /etc/pki/tls/certs/ca-bundle.crt /etc/ssl/cert.pem; do
  [ -f "$bundle" ] && { cat "$bundle" "$CERTS/dev-ca.crt" > "$CERTS/ca-bundle.crt"; break; }
done
[ -f "$CERTS/ca-bundle.crt" ] || cp "$CERTS/dev-ca.crt" "$CERTS/ca-bundle.crt"

echo "created $CERTS/$DOMAIN.crt (*.$DOMAIN), signed by $CERTS/dev-ca.crt"
