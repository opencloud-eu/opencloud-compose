#!/bin/bash
echo "Running custom LDAP entrypoint script..."

cert=/opt/bitnami/openldap/share/openldap.crt
key=/opt/bitnami/openldap/share/openldap.key
# Create the self-signed certificate on the first start and renew it when it
# expires within 30 days: slapd fails to start with an expired certificate.
if [ ! -f "$key" ] || ! openssl x509 -checkend 2592000 -noout -in "$cert" >/dev/null 2>&1
then
	echo "Creating a new self-signed LDAP certificate..."
	openssl req -x509 -newkey rsa:4096 -keyout "$key" -out "$cert" -sha256 -days 365 -batch -nodes
fi
# run original docker-entrypoint
/opt/bitnami/scripts/openldap/entrypoint.sh "$@"
