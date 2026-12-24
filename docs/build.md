# Rede selbst bauen

Voraussetzungen sind ein Apple-Silicon-Mac, Xcode mit den passenden macOS-SDKs und die Xcode-Kommandozeilenwerkzeuge. Die Testversion wird mit Xcode 27 gebaut. Die Mindestversion für die App ist macOS 14.2, für die Offline-Sprecheranalyse macOS 15.

## Entwicklung

```sh
swift test -j 4
./scripts/swiftlint.sh --quiet
VOCAMAC_KEEP_RUNNING=1 ./scripts/build.sh release
```

Das interne Build-Produkt heißt aus Kompatibilitätsgründen `VocaMac.app`. Die Auslieferung verwendet den Namen `Rede.app`. Für einen eigenen Fork solltest du eine eigene Bundle-ID und eine eigene Update-Quelle verwenden. Die automatische Update-Suche ist bei selbst erstellten Builds standardmäßig deaktiviert. Der Build übernimmt die Signatur einer bereits installierten Entwicklungskopie von VocaMac Live, sofern vorhanden. Eigene Builds erfordern einen passenden eigenen Signaturschlüssel.

## Modelle

Für den reinen Quellcode werden keine Kundendaten oder Modellgewichte benötigt. Die Gewichte sind unter eigenen Lizenzen verfügbar. Siehe [Modellnachweise](../Lizenzen/Modelle.txt).

Diese Variablen verweisen auf die Modellordner einer entpackten kompakten Rede-Installation. Die Dateien bleiben außerhalb des Git-Repositories.

```sh
RES="/Applications/Rede.app/Contents/Resources"
export LIVE_DIARIZER_SOURCE="$RES/BundledModels/speaker-diarization"
export LIVE_PILOT_SOURCE="$RES/PilotModels"
LIVE_PACKAGE=lite VOCAMAC_KEEP_RUNNING=1 APP_VERSION=1.4.2 ./scripts/build.sh release
```

`lite` liefert nur Silero und die Sprechererkennung mit. Die Gewichte für die Transkription bleiben im lokalen FluidAudio-Ordner. Für größere Offline-Builds wird `LIVE_PARAKEET_SOURCE` zusätzlich auf die entpackten Parakeet-v3-Gewichte gesetzt. `web` enthält Parakeet v3, CTC, Silero, Sprecheranalyse und Qwen. `update` setzt bei Qwen eine vorherige Ersteinrichtung voraus. `full` benötigt zusätzlich die Gewichte von Parakeet Ultra. Öffentliche Update-Releases sollen eine funktionsfähige Erstinstallation bleiben oder klar auf das Erstinstallationspaket verweisen.

## Veröffentlichung und Update-Vertrauen

Die offizielle Ausgabe trägt die stabile Kennung `local.vocamac.live`. Für die Verteilung über GitHub wird `LIVE_UPDATE_CHANNEL=true` gesetzt. Ein Release erfordert eine gültige Developer-ID-Signatur, die macOS-Notarisierung, eine neue numerische Versionsnummer und einen öffentlichen stabilen GitHub-Release. Die DMG heißt `Rede-<Version>-arm64.dmg`. Der Tag hat die Form `v<Version>`. Der Updater vergleicht den SHA-256-Wert des von GitHub veröffentlichten Assets, die Bundle-ID, die erwartete Version und das Apple-Entwicklerteam. Er prüft die kopierte App mit Gatekeeper, bevor er sie einsetzt.

Anmeldeinformationen, Signaturschlüssel, persönliche Einstellungen und Aufnahmen gehören nie ins Repository oder in die DMG.

### Signiertes Release hochladen

Als Maintainer zuerst die mit `LIVE_UPDATE_CHANNEL=true` gebaute App über die Developer-ID-Verteilung in Xcode notarisiert exportieren und die DMG mit `Rede.app`, einem Link auf Programme, der Kurzanleitung und dem zum Tag passenden Quellcode erzeugen. Den geprüften Commit ins Repository pushen. Release Notes und DMG außerhalb des Arbeitsverzeichnisses ablegen.

```sh
scripts/publish-rede.sh 1.4.2 /Pfad/Rede-1.4.2-arm64.dmg /Pfad/notes.md
```

Dieser Befehl veröffentlicht das Release. Er prüft die Notarisierung und die SHA-256-Prüfsumme, bevor er den Entwurf als neueste Version freigibt. Ohne Zugriff auf die Signierung und das GitHub-Repository ist keine Veröffentlichung möglich.

Der Direktlink `https://github.com/Hassan-Jallous/rede/releases/latest/download/Rede.dmg` benötigt bei jeder Version die Datei `Rede.dmg`. Das Skript veröffentlicht dasselbe Image zusätzlich unter dem versionierten Namen für den Update-Check und prüft beide SHA-256-Werte.
