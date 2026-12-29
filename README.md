# SafeSyncMac

**SafeSyncMac** è un'app macOS MenuBar **Universal Binary (`arm64` + `x86_64`, macOS 13.0+)** progettata per sostituire **MEGAsync** e **Google Drive Desktop** su Apple Silicon e Mac Intel (es. iMac i9), con consumi minimi di RAM/CPU e garanzie **fail-closed Zero-Data-Loss**.

## Caratteristiche principali
- **Autocontenuta (Universal Binary)**: integra `rclone` Universal (`arm64` + `x86_64`) direttamente dentro `SafeSyncMac.app/Contents/Resources/bin/rclone` — funziona su Apple Silicon e Intel senza dover installare Homebrew o `rclone`.
- **Zero-Data-Loss (Fail-Closed)**:
  - Ogni profilo nuovo o importato parte sempre con `enabled: false` e `dry_run: true`.
  - **Sentinel Guard** (`.safesync_sentinel`): blocca immediatamente il ciclo se il disco/cartella viene smontato o spostato, evitando cancellazioni di massa.
  - **Limite `--max-delete`** (default `10`): mette in pausa il profilo in `NEEDS_REVIEW` se troppe eliminazioni locali superano la soglia.
  - **Conflitti Multi-Mac sicuri**: confronta lo stato remoto con `sync_baseline` in SQLite e preserva la versione remota precedente in `_SafeSync_Backup/<YYYY-MM-DD>/<hostname>`.
  - **APFS Copy-on-Write (`clonefile`)**: staging a zero byte per file >50 MB senza bloccare il file originale mentre lo modifichi.
  - **File Solo Cloud (`.cloudstub`)**: deidratazione atomica in 6 step (verifica MD5/dimensione remota prima di spostare nel Cestino, permessi `0444`, tag Finder `"Solo Cloud"`). Cestinare un `.cloudstub` **non cancella mai** il file remoto.
- **Servizi Finder integrati** (tasto destro → Servizi):
  - `SafeSyncMac: Copia link Cloud` (funziona anche direttamente su `.cloudstub` senza scaricare il file)
  - `SafeSyncMac: Apri sul Web` (supporta multi-account Google Drive con `?authuser=<email>`)
  - `SafeSyncMac: Libera spazio locale (Solo Cloud)`
  - `SafeSyncMac: Scarica ora` (o doppio clic su un `.cloudstub`)

---

## Tutorial di Installazione

### 1. Scarica la Release
1. Vai nella sezione **[Releases](../../releases/latest)** di questa repository e scarica `SafeSyncMac-v1.0.0-Universal.zip`.
2. Estrai lo zip: troverai **3 app autocontenute**:
   - **`SafeSyncMac.app`** — L'app principale MenuBar.
   - **`SafeSyncMac-Setup.app`** — Procedura guidata per collegare Google Drive e MEGA.
   - **`SafeSyncMac-AutoTest.app`** — Suite di test automatici per verificare il funzionamento sul tuo Mac.
3. Sposta le 3 app in `/Applications` (o in una cartella locale come `~/Applications`).

### 2. Rimozione quarantena macOS (firma ad-hoc)
Poiché le app sono firmate ad-hoc (senza certificato Apple Developer a pagamento), al primo avvio macOS potrebbe mostrare un avviso Gatekeeper. Per autorizzarle in un solo comando:

```bash
xattr -dr com.apple.quarantine /Applications/SafeSyncMac.app /Applications/SafeSyncMac-Setup.app /Applications/SafeSyncMac-AutoTest.app
```

*(In alternativa: tasto destro sull'app → **Apri** → **Apri**.)*

### 3. Verifica automatica prima dell'uso
Fai doppio clic su **`SafeSyncMac-AutoTest.app`**: eseguirà in automatico tutti i controlli (architettura Universal, `rclone` integrato, UTI `.cloudstub`, `NSServices`, test reale su 80 MB con `SHA-256`, esclusione `venv/`, `--backup-dir`, verifica RAM/CPU in idle) e aprirà il report finale `SafeSyncMac-TestReport.txt`.

### 4. Collega gli account Cloud (Google Drive e MEGA)
Fai doppio clic su **`SafeSyncMac-Setup.app`** e scegli dal menu:
1. **Configura Google Drive (OAuth)**:
   - Inserisci un nome per il remote (es. `gdrive_personal` o `gdrive_work`).
   - Lo script inizializza automaticamente la password cifrata nel Portachiavi (`SafeSyncMac-rclone`) e apre il browser per il login OAuth standard di Google (nessuna API key richiesta).
   - Ripeti per eventuali altri account Google Drive.
2. **Installa e Accedi a MEGA** *(opzionale, se usi MEGA)*:
   - Installa `MEGAcmd` via Homebrew (se non presente) ed esegue il login sicuro con supporto 2FA (`mega-login` + verifica `mega-whoami`).

### 5. Configura i profili in SafeSyncMac (in sicurezza)
1. Avvia **`SafeSyncMac.app`**: apparirà l'icona nella barra dei menu in alto.
2. Clicca sull'icona → **Impostazioni…** → scheda **Profili**:
   - Puoi cliccare **"Importa da MEGAsync / Google Drive"** per rilevare in sola lettura le cartelle esistenti, oppure aggiungere nuovi profili manualmente.
   - Tutti i profili partono **disabilitati** e con **Dry-Run attivo**.
3. **Prima di abilitare un profilo**, metti in pausa o chiudi **MEGAsync** / **Google Drive Desktop** per la stessa cartella (SafeSyncMac blocca automaticamente l'abilitazione in caso di sovrapposizione).
4. Abilita **un profilo alla volta** mantenendo **Dry-Run** attivo, esegui un ciclo di prova (icona sincronizza), poi disattiva **Dry-Run** quando sei soddisfatto.

### 6. Replica su un secondo Mac (es. iMac Intel i9)
1. Sul primo Mac: **Impostazioni → Profili → Esporta Template Cross-Mac** (`safesync_template.json` esporta tutti i profili rimuovendo i percorsi locali specifici della macchina).
2. Copia `SafeSyncMac.app`, `SafeSyncMac-Setup.app` e `safesync_template.json` sul secondo Mac (funzionano nativamente sia su `arm64` che su `x86_64`).
3. Esegui `SafeSyncMac-Setup.app` per autenticare gli stessi nomi di remote (`gdrive_personal`, ecc.).
4. Apri `SafeSyncMac.app` → **Impostazioni → Profili → Importa Template Cross-Mac**, assegna il percorso locale a ciascun profilo e attiva dopo un primo test in Dry-Run.

---

## Build & Test Automatici da Sorgente

Il progetto compila out-of-tree in `/Users/mariosalvucci/DevLocal/SafeSyncMac-build` (eliminato automaticamente a fine build) e produce i bundle finali in `/Users/mariosalvucci/DevLocal/SafeSyncMac-dist/`:

```bash
# Build delle 3 app autocontenute + esecuzione di tutti i 12 test Swift + AutoTest E2E
./scripts/run_all_tests.sh

# Solo build delle 3 app Universal
./scripts/build_app.sh

# Solo verifica CI
./scripts/verify_safesync.sh --ci
```
