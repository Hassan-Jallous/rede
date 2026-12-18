<p align="center"><img src="docs/rede.png" width="104" alt="Rede"></p>

# Rede

**Lokale Diktate und Gesprächsnotizen für Macs mit Apple Silicon.** Halte die rechte Optionstaste gedrückt, sprich und lass die Taste los. Rede fügt den Text in das aktive Eingabefeld ein.

[Neueste Version für den Mac](https://github.com/Hassan-Jallous/rede/releases/latest) · [Fehler melden](https://github.com/Hassan-Jallous/rede/issues) · [Selbst bauen](docs/build.md)

Rede wird von **Hassan Jallous · Cortex Made LLC** als eigenständiger Fork von [VocaMac](https://github.com/VocaHQ/vocamac) mit Komponenten von [WisprDuck](https://github.com/kalepail/wispr-duck) gepflegt. Es besteht keine Verbindung zu anderen gleichnamigen Apps.

![Meeting-Notizen mit synthetischen Beispieldaten](docs/meeting.png)

## Installation

1. Lade die Datei mit der Endung `arm64.dmg` unter Releases. Ziehe **Rede** nach **Programme** und öffne die App dort. Für die automatische Sprechertrennung brauchst du macOS 15 oder neuer.
2. Erlaube Mikrofon, Bedienungshilfen und Eingabeüberwachung. Systemaudio wird für die Musikabsenkung und den Ton der Gegenseite benötigt.
3. Wähle Deutsch und Parakeet v3. Beim ersten Start richtet der Mac die Modelle ein. Probiere das Diktieren zunächst in einer leeren Notiz aus.

**Umstieg von VocaMac Live 1.3.3.3 und älter.** Beende die alte App und öffne Rede. Entferne die alte App aus den Anmeldeobjekten, falls dort noch ein alter Eintrag steht. Rede verwendet dieselbe lokale App-Kennung und denselben Datenordner. Starte nur eine Kopie. macOS kann bei einem Wechsel der Signatur erneut nach Berechtigungen fragen.

## Was sich gegenüber der Basis geändert hat

- Kompakte Diktierblase und laufende Textvorschau. Die Musik wird während des Diktats standardmäßig auf 30 % der vorherigen Lautstärke abgesenkt.
- Optionales Lernen von Korrekturen und Fachbegriffen, sofern die Ziel-App das Textfeld über die Bedienungshilfen lesbar macht.
- **Meetings** speichert Mikrofon und Gegenseite getrennt. Sprecher lassen sich nachträglich zuordnen. Auf Macs mit weniger als 16 GB beginnt die Transkription nach dem Stopp.
- Lokale Notizen mit anklickbaren Zeitangaben. Sprecherzuordnung, Zahlen und Aufgaben vor der Weitergabe prüfen.
- Eigener Update-Kanal für Rede. Die App prüft beim Start und danach regelmäßig, ob ein neueres stabiles Release verfügbar ist. Du entscheidest über Download und Neustart. Unter **Settings → About → Check for updates** kannst du selbst nachsehen.

## Daten und Modelle

Hol vor dem Start eines Meetings die Zustimmung aller Beteiligten ein. Auch wenn du in der Konferenz-App stummgeschaltet bist, kann Rede dein Mikrofon weiter aufnehmen. Ein Browser kann den Ton mehrerer Tabs liefern. Schließe die Aufnahme ausdrücklich über **Beenden** ab.

Diktate und Meetings werden in der Standardkonfiguration lokal verarbeitet. Die Update-Prüfung sendet die App-Version an GitHub. Sie überträgt keine Gespräche oder Diktate. Optionale Modelle können weitere Downloads benötigen. Ein manuell konfigurierter externer Dienst kann Daten für Diktate verarbeiten. Meetings verweigern externe Spracherkennung.

Rede nutzt den lokalen Ordner `~/Library/Application Support/VocaMac Live`. Die einstündige Frist für Diagnoseprotokolle gilt nicht für gespeicherte Meetings oder den Diktatverlauf. Im Verlauf kannst du Aufnahmen löschen.

## Mitmachen

Beschreibe in einem Issue deine macOS- und Rede-Version, das erwartete Verhalten und Schritte zum Nachstellen. Nutze erfundene Beispielsätze und poste keine Kundenaufnahmen, privaten Protokolle oder Zugangsdaten.

## Herkunft und Lizenz

Ausgangspunkt ist [VocaMac 1.3.2](https://github.com/VocaHQ/vocamac/tree/f6f76838a53f8537d123a1d2afe33ee8d0f232ba). Änderungen am 19. Dezember 2026 umfassen Diktieroberfläche, Aufnahme, Korrekturen, Meetings, Branding und die Verteilung über GitHub. Die Namensräume in Swift und die Bundle-ID bleiben aus Kompatibilitätsgründen bestehen. Die Rechte an den ursprünglichen Beiträgen liegen bei den jeweiligen Mitwirkenden.

[AGPL-3.0](LICENSE) · [Lizenzen und Modellnachweise](Lizenzen) · [Hinweise zu WisprDuck](Sources/VocaMac/Resources/WisprDuck-NOTICE.txt)
