@AGENTS.md

# Hinweise für Claude

## Projekt
Protronic-Fork von [opencloud-eu/opencloud-compose](https://github.com/opencloud-eu/opencloud-compose):
Docker-Compose-Setup für OpenCloud (Traefik, Keycloak/LDAP, Collabora bzw. Euro Office,
Volltextsuche, Radicale, Yjs, Monitoring, ClamAV) plus eigene Web-Extensions.

- `docker-compose.yml` ist der Kern; die Teil-Dateien in `traefik/`, `external-proxy/`,
  `idm/`, `weboffice/`, `search/`, `storage/`, `monitoring/`, `radicale/`, `yjs/`,
  `antivirus/` werden über `COMPOSE_FILE` in `.env` kombiniert (README, Abschnitt
  „Understanding the COMPOSE_FILE Variable“). `config/` enthält die Konfiguration der Dienste.
- Neue oder geänderte Variablen in `.env.example` dokumentieren (und in
  `.env.demo-server.example`, wenn sie dort gebraucht werden).
- `web-app-submodules/`: eigene Web-Extensions als Git-Submodule, dazu
  `build-web-extensions.sh` und `deploy-built-apps.sh` (siehe README dort).
  `typst-editor/` und `typst-wysiwyg/` liegen direkt in diesem Repository. Die
  übrigen Apps haben eigene Repositories: Änderungen daran gehören dorthin; hier nur
  den Submodul-Stand anheben, wenn das Issue es verlangt. `flowberry` ist privat und
  im CI nicht ausgecheckt.
- Code, Kommentare und Doku sind englisch wie upstream; Issues und PRs auf Deutsch.

## Befehle
- Compose prüfen: `cp .env.example .env` (einmalig, `.env` ist ignoriert), dann
  `docker compose -f docker-compose.yml -f <weitere Dateien> config -q` für jede
  betroffene Kombination, z. B. mit `traefik/opencloud.yml` oder
  `idm/ldap-keycloak.yml`.
- Shell-Skripte: `shellcheck web-app-submodules/*.sh`. Es gibt bestehende Warnungen;
  keine neuen hinzufügen.
- Web-Extensions bauen:
  `OC_APPS_DIR=/tmp/oc-apps ./web-app-submodules/build-web-extensions.sh --native <app> …`
  (ohne `--native` in Docker-Containern; Liste: `--list`). `OC_APPS_DIR` außerhalb des
  Repositorys setzen: Der Standard `config/opencloud/apps` enthält die eingecheckte App
  `maps`, die ein Build sonst überschreibt.
- Keine Container starten, die Ports belegen oder Daten anlegen (`docker compose up`);
  `config -q` reicht zur Prüfung.

## Deployment
`main` wird nach Forgejo gespiegelt. Jeder Push auf `main` startet dort
`.forgejo/workflows/web-extensions.yml`: Web-Extensions bauen, auf den OpenCloud-Server
kopieren, OpenCloud neu starten. Ein Merge ist also ein Deployment.
- `.forgejo/` nur ändern, wenn das Issue es ausdrücklich verlangt.
- Nichts deployen, keine ssh-Verbindungen zu Servern, keine echten Zugangsdaten,
  Domains oder Zertifikate ins Repository (`.env`, `certs/`, `config/traefik/dynamic/`
  sind ignoriert).

## Arbeiten über GitHub (AI Coding Agent: Labels `ai:claude`, `ai:claude-opus`, `ai:mistral`, `ai:mistral-large` bzw. Kommentar `@…`)
- Antworte in Issues und PRs auf Deutsch.
- Größere Aufträge in unabhängige Teilaufgaben zerlegen und diese parallel an Subagenten geben
  (`worker`, und wo vorhanden `worker-fast` für einfache Teile; verschiedene Dateien pro Worker);
  kleine Aufträge direkt erledigen.
- Nicht selbst committen oder pushen: Das übernimmt der Workflow `ai-agent.yml`
  (Branch `ai/issue-…` plus Pull Request bzw. Commit auf den PR-Branch); gemergt wird
  nach Review durch einen Menschen.
- Ist eine Anforderung unklar, ändere nichts und formuliere die Rückfragen in deiner
  Zusammenfassung, statt zu raten.
- Vor der Zusammenfassung die passenden Prüfungen von oben ausführen und das Ergebnis
  nennen. Im PR beschreiben, was nach dem Deployment im Browser bzw. auf dem Server
  zu prüfen ist.
- Keine Änderungen an Workflows (`.github/`, `.forgejo/`) und `renovate.json`, außer das
  Issue verlangt es ausdrücklich.
- Upstream ist opencloud-eu/opencloud-compose: Dateien von dort nur so weit ändern wie
  nötig und das im PR nennen, damit spätere Upstream-Merges einfach bleiben.
