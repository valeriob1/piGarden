# Migrazione del Pi di piGarden a Raspberry Pi OS trixie

Dal Raspbian 10 Buster (fuori supporto) a Raspberry Pi OS Lite 32-bit del
2026-09-15 (Debian 13 trixie), sullo stesso Pi Zero W, cambiando solo la microSD.
**Stesso codice di oggi** (lejubila `10045d5`): una cosa sola per volta. Il
passaggio al fork si valuta dopo qualche settimana.

La scheda vecchia non si tocca: resta accanto al Pi come rollback.

## File

| File | Dove gira | Cosa fa |
|---|---|---|
| `write-card.sh` | Mac, con sudo | scrive l'immagine **solo** su `/dev/rdisk4` dopo averne verificato identità e dimensione, poi rilegge e confronta l'impronta |
| `prepare-card.sh` | Mac | cloud-init (`user-data` con la chiave del Mac, `meta-data`), file `ssh`, WiFi e Bluetooth integrati spenti |
| `wifi-card.sh` | Mac | `network-config`: WiFi solo sulla chiavetta AR9271, nome e password digitati con `read -s` |
| `bundle-old.sh` | Pi vecchio | archivio con codice, stato, log corrente, `/etc/piGarden.conf`, crontab, chiavi SSH |
| `install.sh` | Pi nuovo | installazione a fasi con controlli: `prepare`, `check`, `relay-test`, `activate`, `verify` |
| `card/` | | modelli di `user-data` e `meta-data` |

Fuori dalla repo, in `~/pigarden-migration/` (0700): `wiringpi_3.20_armhf.deb` e,
il giorno dello scambio, il pacchetto con la configurazione. Il pacchetto contiene
credenziali: non va mai nella repo.

## Scelte e trappole verificate (4 ottobre 2026)

- **Rete dalla chiavetta USB AR9271**, riconosciuta dal MAC `24:ec:99:a6:4c:d7`
  (la prenotazione DHCP di .20.9 è legata a lei). WiFi integrata spenta con
  `dtoverlay=disable-wifi`, come oggi. Il firmware (`firmware-atheros`) è
  nell'immagine. Se al primo avvio la chiavetta non partisse, il Pi non ha rete:
  si rimette la scheda vecchia.
- **Dal Pi GitHub e deb.debian.org sono bloccati**; i repository Raspberry Pi
  (`raspbian.raspberrypi.com`, `archive.raspberrypi.com`) rispondono. WiringPi e il
  codice passano dal Mac.
- **WiringPi 3.20, difetto del pacchetto**: `libwiringPi.so` e `libwiringPiDev.so`
  sono link al percorso della macchina di build (`/home/evil/...`), e `gpio` li cerca
  proprio con quel nome. `install.sh prepare` li ricollega alla libreria vera.
- **`net-tools` serve**: il codice originale chiama `/sbin/ifconfig`
  (`send_identifier`); senza, ogni comando scrive un errore su stderr.
- **Un'apertura con `force` registra stato 2**, non 1 (piGardenWeb considera aperto
  ogni stato > 0).
- `/etc/piGarden.conf` resta identico: `/usr/local/bin/gpio` e `/usr/local/bin/jq`
  diventano link ai programmi di sistema.
- **Locale italiano**: sicuro per piGarden, le date usate nei calcoli e nel cron
  hanno sempre un formato esplicito. Cambiano solo le righe del log locale.
- L'ora arriva da NTP pubblico (`0.debian.pool.ntp.org`): `install.sh` controlla che
  sia sincronizzata, altrimenti il cron irrigherebbe all'ora sbagliata.
- Si portano solo il log corrente e lo stato: i 325 log ruotati (16 MB, dal 2021)
  restano sulla scheda vecchia. Il link del Pi va a ~15 KB/s.
- Nessun hook attivo in `events/` (solo `.gitignore`): niente da portare.
- `/etc/cron.d/php` è un residuo: non si porta.
- **Procedura guidata dell'utente** (`userconf-pi`, `userconfig.service`): è attiva
  nell'immagine e, se partisse, aspetterebbe su `tty8` una tastiera che non c'è.
  Non parte perché il modulo cloud-init di Raspberry Pi OS
  (`distros/raspberry_pi_os.py`, `add_user`) la maschera quando crea l'utente `pi`,
  e `userconfig` è ordinato dopo `cloud-config.service`. Per questo `user-data`
  deve continuare a dichiarare `users: [default]`.
- SSH: `sshswitch` lo accende se trova il file vuoto `ssh` sulla partizione di
  avvio; `user-data` lo abilita anche con `runcmd`.

## Collaudo a secco (fatto il 4 ottobre)

- `user-data` e `network-config` validati con cloud-init 26.1; `netplan generate`
  produce la connessione NetworkManager legata al MAC della chiavetta, anche con
  apostrofi e virgolette in SSID e password.
- `prepare-card.sh` e `wifi-card.sh` provati su una cartella finta (`TEST_BOOT`),
  con il bash 3.2 di macOS.
- `bundle-old.sh --sanitized` eseguito sul Pi vecchio vero.
- `install.sh` eseguito per intero in un container `debian:trixie-slim` con un
  `gpio` finto e il pacchetto sanificato: 0 errori in tutte le fasi; socket server
  verificato con `status` (JSON) e con credenziali sbagliate (rifiutate).
- **Non provabile a secco**: WiringPi sull'hardware, la chiavetta, il riavvio vero,
  l'NTP. Si verificano sul Pi con `check`, `relay-test` e `verify`.

## Oggi: preparare la scheda

```bash
bash ~/Documents/GitHub/piGarden/migration/trixie/write-card.sh <percorso>/2026-09-15-raspios-trixie-armhf-lite.img
bash ~/Documents/GitHub/piGarden/migration/trixie/prepare-card.sh
bash ~/Documents/GitHub/piGarden/migration/trixie/wifi-card.sh
diskutil eject disk4
```

## Il giorno dello scambio

**Prima di spegnere il Pi vecchio** (da remoto):

```bash
# 1. chiudere tutto e fare il pacchetto
ssh pi@192.168.20.9 'cd ~/piGarden && ./piGarden.sh close_all force && ./piGarden.sh ev_status_all'
scp migration/trixie/bundle-old.sh pi@192.168.20.9:/tmp/
ssh pi@192.168.20.9 'bash /tmp/bundle-old.sh'
scp pi@192.168.20.9:/tmp/pigarden-bundle.tgz pi@192.168.20.9:/tmp/pigarden-bundle.tgz.sha256 ~/pigarden-migration/
(cd ~/pigarden-migration && shasum -a 256 -c pigarden-bundle.tgz.sha256)
# 2. spegnimento pulito
ssh pi@192.168.20.9 'sudo poweroff'
```

**Sul posto**: chiudere l'acqua a monte, cambiare la scheda, riaccendere. Il primo
avvio di trixie sul Zero è lento (espansione del disco, cloud-init, locale):
contare qualche minuto.

**Da remoto, sul Pi nuovo:**

```bash
ssh-keygen -R 192.168.20.9           # il Pi nuovo ha una chiave host nuova
ssh pi@192.168.20.9 'mkdir -p ~/migration'
scp ~/pigarden-migration/pigarden-bundle.tgz* ~/pigarden-migration/wiringpi_3.20_armhf.deb \
    migration/trixie/install.sh pi@192.168.20.9:migration/
ssh pi@192.168.20.9 'bash ~/migration/install.sh prepare'
ssh pi@192.168.20.9 'bash ~/migration/install.sh check'
ssh -t pi@192.168.20.9 'bash ~/migration/install.sh relay-test'   # acqua chiusa, si ascoltano i rele'
ssh pi@192.168.20.9 'bash ~/migration/install.sh activate'
ssh pi@192.168.20.9 'sudo reboot'
ssh pi@192.168.20.9 'bash ~/migration/install.sh verify'
```

Poi: dashboard di piGardenWeb (`http://192.168.99.95`) mostra le zone e il meteo;
sul posto, controllare il sensore di pioggia (il GPIO 7 resta fisso a 1, "asciutto",
anche con il filo staccato). Riaprire l'acqua a monte.

## Passaggio alla SanDisk Endurance (dopo lo scambio)

trixie gira sulla microSD da 16 GB riciclata dallo spioncino (non Endurance). Per
portarlo sull'Endurance da 32 GB, che fino ad allora tiene Buster come rollback
(immagine verificata in `~/pigarden-migration/pigarden-buster-endurance-20261006.img.gz`),
il Mac ha un solo lettore, quindi si passa da un file:

```bash
ssh pi@192.168.20.9 'cd ~/piGarden && ./piGarden.sh close_all force && sudo poweroff'
# scheda da 16 GB nel Mac
bash migration/trixie/clone-card.sh read      # -> ~/pigarden-migration/pigarden-trixie-16gb.img
# Endurance nel Mac
bash migration/trixie/clone-card.sh write     # scrive e verifica, poi espelle
# Endurance nel Pi, riaccendere; poi allargare la partizione Linux a 32 GB
ssh pi@192.168.20.9 'sudo raspi-config nonint do_expand_rootfs && sudo reboot'
ssh pi@192.168.20.9 'bash ~/migration/install.sh verify'
```

`clone-card.sh` accetta solo la scheda attesa (dimensione esatta) e verifica come
`write-card.sh`: byte per byte fuori dalla FAT, file per file dentro. L'immagine della
16 GB resta come backup di trixie; la 16 GB diventa il rollback.

## WiFi che non si riprende (6 ottobre 2026: 11 giorni offline)

Con segnale a -87 dBm l'handshake WPA a volte non si chiude. NetworkManager lo
tratta come password sbagliata, chiede una chiave nuova a nessuno ("no-secrets") e
**blocca la connessione per sempre**: il Pi resta vivo (piGarden scrive il log ogni
minuto) ma senza rete, e gli access point non vedono piu' tentativi. Ricostruito dai
log UniFi in VictoriaLogs, dal log di piGarden e dallo stato di NetworkManager sulla
scheda. Il 17 ottobre e' successo di nuovo al primo avvio dall'Endurance.

**Collaudo del 17/10/2026** in una VM Debian trixie usa-e-getta su `pve`
(NetworkManager 1.52.1 e wpa_supplicant 2.10 come il Pi), radio virtuali
`mac80211_hwsim`, access point `hostapd` in un namespace separato, connessione uguale
a quella generata da netplan sul Pi; guasto simulato cambiando la password dell'AP
(stesso evento per il client: disconnessione durante l'handshake):

| Prova | Risultato |
|---|---|
| 1. default (il Pi oggi) | un tentativo, `no-secrets`, mai piu' ricollegato con l'AP di nuovo ok: **guasto riprodotto** |
| 2. `connection.auth-retries=0` + `autoconnect-retries=0` | identico alla 1: **non servono** |
| 2b. idem, in fase di attivazione (come al boot) | identico: non servono nemmeno li' |
| 3. timer `pigarden-wifi-kick` | primo tentativo del timer con AP guasto fallisce senza danni; **ricollegato al ciclo dopo il ritorno dell'AP** |
| 4. applicare lo script a connessione attiva | 250/250 ping, nessuna riassociazione |

Il collaudo ha trovato due difetti poi corretti: il timer cercava la chiavetta per
MAC, ma da scollegato NetworkManager usa un MAC casuale (ora riconosce anche il
`permaddr`); la cartella `journald.conf.d` puo' non esistere.

**25 dicembre 2026: da 5 minuti a 1 minuto** (`AccuracySec=5s`, giornale solo dei tentativi). Stesso
banco (Debian 13, `mac80211_hwsim`), secondi dal ritorno dell'AP al collegamento:

| Prova | 5 minuti | 1 minuto |
|---|---|---|
| guasti simulati | 228, 235 | 66, 51, 4, 45, 59 |
| AP spento 150 s | non provato | 5 |
| installazione a connessione attiva | - | 750/750 ping, nessuna riassociazione |

Rimedio (appena il Pi torna in rete):

```bash
scp migration/trixie/wifi-resilience.sh pi@192.168.20.9:migration/
ssh pi@192.168.20.9 'bash ~/migration/wifi-resilience.sh'
```

Timer che ogni minuto riattiva la chiavetta **solo se e' scollegata**, e giornale
di sistema persistente (50 MB). La causa di fondo resta il segnale.

### Se il Pi non torna in rete: scheda gia' corretta (piano B)

Il Pi offline non puo' ricevere lo script, e al riavvio del 17/10 il primo
tentativo WiFi e' fallito. Per non dipendere dalla fortuna c'e' un'immagine con la
correzione **gia' installata**: `~/pigarden-migration/pigarden-trixie-wififix.img`
(sha256 `e89c1f9f…9c83`). E' l'immagine della 16 GB del 17/10 con il journal ext4
recuperato (`e2fsck -fy`, il Pi era stato spento staccando la corrente) e, scritti
con `debugfs -w` e riletti, gli stessi file di `wifi-resilience.sh`
(`/usr/local/sbin/pigarden-wifi-kick` 755, servizio e timer 644, collegamento in
`timers.target.wants`, `journald.conf.d/pigarden.conf` persistente), tutti `root`.

Sul posto, con il Mac:

```bash
# Endurance dal Pi al Mac
IMG=~/pigarden-migration/pigarden-trixie-wififix.img bash migration/trixie/clone-card.sh write
# Endurance nel Pi, corrente; se il primo tentativo WiFi fallisce, il timer
# riprova 5 minuti dopo l'avvio e poi ogni 5 minuti
```

Riscrive l'Endurance: si perdono solo le righe di log scritte dal Pi dopo il 17/10
alle 19:01. Poi, da remoto: `raspi-config nonint do_expand_rootfs` + riavvio +
`install.sh verify`.

**Rollback**: spegnere, rimettere la scheda vecchia, riaccendere, e sul Mac
`ssh-keygen -R 192.168.20.9` (torna la chiave host vecchia).

**Dopo**: cancellare `~/pigarden-migration/pigarden-bundle.tgz*` dal Mac e
`~/migration/pigarden-bundle.tgz*` dal Pi (contengono le credenziali).

### Com'e' finita (9 novembre 2026)

Il piano B non e' servito: il quadro non si e' dovuto aprire.

- Dal 17/10 ogni accensione dava uno o pochi tentativi, tutti falliti allo stesso
  punto (l'access point manda l'EAPOL M1, la chiavetta non risponde) con il
  segnale a -87/-88 dBm. Un hotspot dell'iPhone con lo stesso SSID non ha
  funzionato (causa non chiarita).
- Ha funzionato un **router portatile vicino al quadro** con lo stesso SSID e la
  stessa password: il Pi si e' collegato subito, perche' il profilo di
  NetworkManager e' legato al nome della rete, non all'access point.
- Da li', via SSH, `bash ~/migration/wifi-resilience.sh` (connessione rimasta su),
  poi spento il router: il Pi e' tornato da solo sull'access point di casa,
  su 192.168.20.9 a -72 dBm. Poi `do_expand_rootfs`, riavvio e
  `install.sh verify` con 0 errori.

**Trappola della chiave SSH.** La scheda autorizza solo la chiave messa in
`card/user-data` al momento della preparazione. Se quella chiave non compare in
`~/.ssh/config` (si passa con `-i`), una pulizia delle chiavi "inutilizzate"
la cancella e il Pi non si raggiunge piu' nemmeno quando torna in rete. Il 1/11
e' andata cosi' ed e' servito recuperarla da Time Machine. Ora sul Pi ci sono
piu' chiavi e il Mac ha una voce `pigarden` in `~/.ssh/config`.
