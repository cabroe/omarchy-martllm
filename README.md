# Omarchy MartLLM Plugin (`martllm.usage`)

Ein natives [Omarchy](https://omarchy.org/)-Shell-Plugin (Bar-Widget + Popup-Panel), das Guthaben, Kosten, Einsparungen, Token-Verbrauch, Modell-Aufschlüsselung, Latenz und Fehlerstatistiken deines [MartLLM](https://martllm.com/de/docs)-Accounts direkt in der Statusleiste anzeigt.

A native Omarchy shell bar widget and popup panel displaying live prepaid balance, API spend, list-price savings, token usage, model breakdown, latency, and error statistics for your MartLLM account.

## Features

- **Bar-Widget** mit MartLLM-Logo und Live-Anzeige von verfügbarem Guthaben (oder Zeitraum-Kosten / nur Icon), plus Warn-Hervorhebung bei niedrigem Guthaben.
- **Guthaben & Reichweite** (`GET /v1/balance`): verfügbares Guthaben (`available_usd`), Gesamtguthaben (`balance_usd`), reservierte Beträge (`held_usd`) und geschätzte Reichweite in Tagen anhand des 7-Tage-Verbrauchs.
- **Zeitraum-Auswahl** (`GET /v1/analytics`): `24h`, `7d`, `30d` und `90d` mit Vergleich zum Vorzeitraum.
- **Kennzahlen-Kacheln**: Kosten + Trend vs. Vorzeitraum, Ersparnis ggü. Listenpreis, Anfragen + Erfolgsquote, Tokens + Cache-Anteil.
- **Verlaufsdiagramm**: Interaktives Balkendiagramm (Kosten `$` oder Anfragen) pro Stunde (`24h`) bzw. pro Tag (`7d`/`30d`/`90d`) mit Hover-Tooltips.
- **Live-Ticker (Keys → Modelle & aktive Modelle)**:
  - **Ticker-Leiste** direkt im Panel (rotiert über aktive `Key → Modell`-Zuordnungen und erkannte Live-Deltas).
  - **Live-Tab**: Zeigt pro API-Key, welches Modell gerade / in den letzten 24 Std. genutzt wird (inkl. Inline-Umbenennung von Key-UUIDs z. B. zu `Claude Code` oder `OpenCode`), alle aktuell genutzten Modelle inkl. zugeordneter Keys sowie einen Live-Feed der letzten Deltas & Anfragen.
  - Optional auch direkt in der Statusleiste (`barDisplay: "balance+live"` oder `"live"`).
- **Detail-Tabs**:
  - **Live**: Aktive Keys → Modelle, genutzte Modelle (24h) und Live-Ticker-Feed.
  - **Modelle**: Top-Modelle nach Kosten, Anteil, Anfragen, Tokens und Ersparnis.
  - **Aufschlüsselung**: Kosten nach Typ (`text`, `image`, `video`, `audio`), API-Schlüssel und generierten Medien.
  - **Status / Health**: TTFT (`p50`/`p95`), Antwortzeit (`p50`/`p95`), Ausgabegeschwindigkeit (`tok/s`), Streaming-Anteil, Spitzenminute und letzte Fehler (`client` vs. `provider`).
- **Zweisprachig (DE / EN)**: Folgt automatisch der Omarchy-Spracheinstellung (`i18n/de.json`, `i18n/en.json`) inkl. lokaler Zahlen- und Datumsformatierung.
- **Sicherheit**: API-Schlüssel wird niemals per CLI-Argument übergeben (nur über `stdin` gespeichert mit Rechten `0600`), nur feste HTTPS-Endpunkte auf `api.martllm.com`, Größenlimits, Timeouts, `Text.PlainText` überall.

## Installation

### Aus einem Git-Repository (empfohlen)

```bash
omarchy plugin add https://github.com/cabroe/omarchy-martllm.git --enable
```

### Lokal direkt aus diesem Verzeichnis testen

```bash
omarchy plugin validate /home/cabroe/.gemini/antigravity/scratch/omarchy-martllm
cp -r /home/cabroe/.gemini/antigravity/scratch/omarchy-martllm ~/.config/omarchy/plugins/martllm.usage
omarchy-shell shell rescanPlugins
omarchy plugin enable martllm.usage
```

> Hinweis: Keine Symlinks im Plugin-Ordner verwenden — `omarchy plugin validate` lehnt Symlinks aus Sicherheitsgründen ab.

## API-Schlüssel einrichten

Das Plugin sucht den MartLLM API-Schlüssel (`ull_...`) in folgender Reihenfolge:

1. **Eigene Schlüsseldatei** (`apiKeyFile` in den Widget-Einstellungen in `~/.config/omarchy/shell.json`)
2. **Direkt im Panel gespeichert** (Schlüssel-Button `󰌋` oder Taste `a` im Panel → wird privat unter `~/.local/state/omarchy/settings/martllm-key` mit `chmod 0600` abgelegt)
3. **Umgebungsvariable** `MARTLLM_API_KEY` (oder Legacy `UBERLLM_API_KEY`)
4. **MartLLM CLI-Datei** `~/.uberllm/key` (angelegt von `npx martllm init`)

## Einstellungen (`shell.json` / Bar Settings)

Alle Optionen erscheinen automatisch in den Omarchy Bar-Einstellungen (`omarchy launch bar-settings`):

| Option | Standard | Beschreibung |
| --- | --- | --- |
| `autoRefresh` | `true` | Hintergrund-Aktualisierung aktivieren/deaktivieren |
| `refreshMinutes` | `5` | Abrufintervall in Minuten (`1`–`60`) |
| `defaultPeriod` | `"30"` | Standard-Zeitraum in Tagen (`"1"`, `"7"`, `"30"`, `"90"`) |
| `barDisplay` | `"balance"` | Anzeige in der Bar: `"balance"`, `"spend"` oder `"icon"` |
| `lowBalanceThreshold` | `2` | Schwellwert in USD für Warnfarbe (`0` deaktiviert) |
| `timezone` | `""` | Optionale IANA-Zeitzone (z. B. `Europe/Berlin`, leer = Auto) |
| `apiKeyFile` | `""` | Optionaler Pfad zu einer API-Schlüsseldatei |

## Bedienung & Shortcuts

- **Bar-Klicks**: Links = Panel öffnen/schließen · Mittelklick = Jetzt aktualisieren · Rechtsklick = MartLLM-Dashboard im Browser öffnen
- **Im Panel**:
  - `1` / `2` / `3` / `4`: Zeitraum (`24h` / `7d` / `30d` / `90d`)
  - `r`: Sofort aktualisieren
  - `a`: API-Schlüssel-Eingabe öffnen/schließen
  - `d`: MartLLM-Dashboard öffnen
  - `m`: Diagramm zwischen Kosten (`$`) und Anfragen wechseln
  - `←` / `→` (`h` / `l`): Zwischen Detail-Tabs wechseln
  - `↑` / `↓` (`j` / `k`): Scrollen
  - `Tab`: Zum nächsten Bar-Panel wechseln
  - `Esc`: Schließen
- **IPC**:
  - `omarchy-shell martllm.usage toggle`
  - `omarchy-shell martllm.usage refresh`
  - `omarchy-shell martllm.usage state`

## Tests & Validierung

```bash
omarchy plugin validate .
node tests/model.test.js
python3 -B -m unittest discover -s tests -v
```

## License

MIT
