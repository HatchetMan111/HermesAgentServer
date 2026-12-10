# HermesAgentServer

Hermes Agent (Nous Research) als **LXC-Container auf Proxmox VE** — mit Gateway als systemd-Dienst und der **Webapp** (identische Oberfläche wie die Desktop-App) im Browser auf Port **9120**.

Die native Desktop-App wird dabei **nicht** im Container installiert (Electron-GUI in einem headless LXC wäre Xvfb/noVNC-Bastelei). Stattdessen läuft der Agenten-Kern headless im LXC; die Desktop-App kannst du auf deinem eigenen PC installieren und als Remote-Backend auf diesen Container zeigen lassen — oder du nutzt direkt die Webapp, die denselben Workspace (Chat, Dateien, Terminal, Routinen) in jedem Browser zeigt.

**Upstream:** https://hermesagent.com · https://github.com/NousResearch/hermes-agent (MIT)

## Installation (Einzeiler)

Auf dem Proxmox-Host als root:

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/HermesAgentServer/main/install/hermes-agent.sh)"
```

Der Installer erstellt einen unprivilegierten LXC (Standard: 2 vCPU, 4 GB RAM, 24 GB Disk, nächste freie ID ab 200, DHCP), installiert Hermes über den offiziellen Installer (Kanal `stable`), richtet den Gateway als systemd-**System**-Service ein (Autostart beim Booten), setzt das Webapp-Login und aktiviert die Webapp auf `0.0.0.0:9120`. Der Webapp-Build beim ersten Start dauert einige Minuten — die Ausgabe läuft live mit.

Am Ende zeigt die **Summary** URL, Benutzer und Passwort der Webapp sowie das CT-Root-Passwort.

Optional mit Optionen (direkt hinter dem schließenden Anführungszeichen):

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/HermesAgentServer/main/install/hermes-agent.sh)" --id 215 --ram 6144 --disk 32
```

Alle Optionen: `--help` (u. a. `--storage`, `--template`, `--ip`/`--gateway`, `--port`, `--web-user`, `--web-password`, `--channel`, `--hostname`, `--bridge`, `--force`, `--yes`).

## Erster Start

1. `http://<CT-IP>:9120` im Browser öffnen und mit Benutzer/Passwort aus der Summary einloggen (Standard-Benutzer `admin`).
2. Setup-Guide durchlaufen: Modell/Provider wählen — z. B. Nous Portal (Gratis-Modell inklusive, kein Account nötig für die Basis-App) oder eigener API-Key (OpenAI, Anthropic, OpenRouter …).
   Alternativ im Terminal: `pct exec <CT-ID> -- /root/.hermes/hermes-agent/.hermes/bin/hermes setup`
3. Chatten wie in der Desktop-App — Sessions, Memory und Skills liegen im Container unter `/root/.hermes`.

## Desktop-App lokal verbinden (optional)

Hermes Desktop auf dem eigenen PC installieren und dort unter den Maschinen/Verbindungen diesen Container als **Remote-Backend** eintragen (`http://<CT-IP>:9120`). Die Desktop-App startet keinen eigenen Agenten, sondern verbindet sich mit dem Gateway im LXC — gleiche Sessions, gleiche API-Keys, gleiche Memory. Der Gateway muss dafür laufen (macht der systemd-Service).

## Verwaltung

```bash
# Status (zeigt URL + Zugangsdaten aus dem CT)
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/HermesAgentServer/main/install/hermes-agent.sh)" --status

# Update (Hermes auf neuesten stable-Release-Stand; Config/Login/Passwort bleiben)
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/HermesAgentServer/main/install/hermes-agent.sh)" --update

# Deinstallation (löscht den Container inkl. aller Hermes-Daten!)
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/HermesAgentServer/main/install/hermes-agent.sh)" --uninstall --yes

# Mit expliziter Container-ID (wenn der Hostname nicht gefunden wird)
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/HermesAgentServer/main/install/hermes-agent.sh)" --status --id 215
```

Logs im Container: `journalctl -u hermes-gateway -f`, Setup-Log `/var/log/hermesagent-inner.log`, Upstream-Installer-Log `/root/.hermes/logs/install.log`. Zugangsdaten liegen (0600) in `/root/hermesagent-auth.txt`.

## Sicherheitshinweise

- Die Webapp ist **Plain-HTTP im LAN**. Login-Schutz per Passwort-Provider ist aktiv, aber Mikrofon (Diktat), Zwischenablage und Benachrichtigungen brauchen einen Secure Context (HTTPS). Für volle Funktion später z. B. per Tailscale Serve oder Reverse-Proxy auf `127.0.0.1:9120` im Container legen (`webapp.public_url`).
- **Port 9120 niemals ins Internet forwarden.** Der Agent hat Shell-Rechte im Container und läuft als root im LXC (Isolation durch den Container).
- Das generierte Webapp-Passwort wird in der Summary gezeigt und im CT unter `/root/hermesagent-auth.txt` gespeichert — bei Bedarf mit `--web-password` ein eigenes setzen oder über `hermes webapp password` im Container ändern.

## Probleme?

- **Webapp antwortet nicht:** `pct exec <CT-ID> -- journalctl -u hermes-gateway -e` und `pct exec <CT-ID> -- /root/.hermes/hermes-agent/.hermes/bin/hermes webapp --status`
- **Kein Provider/Modell eingerichtet:** Setup-Guide in der Webapp beim ersten Login oder `hermes setup` im Container.
- **Voller Trace:** Einzeiler mit `--debug` anhängen.

## Tests

`tests/run-harness.sh` führt den Installer in einem User-Namespace mit gemockten Proxmox-Befehlen (pct/pvesm/pveam) und einem Fixture-upstream-Installer aus und prüft den kompletten Ablauf ohne echten Container.
