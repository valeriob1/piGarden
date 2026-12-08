#!/bin/bash
#
# Sorveglianza del meteo online di piGarden, con un monitor "push" di Uptime Kuma.
#
# Se piGarden non riesce più a leggere il meteo (rete caduta, servizio fermo,
# firewall), continua a decidere con l'ultimo dato letto senza dirlo a nessuno:
# il blocco dell'irrigazione per pioggia online smette di funzionare in silenzio.
#
# Questo script guarda quando è stato scritto l'ultima volta
# $STATUS_DIR/last_weather_online (i driver meteo lo riscrivono solo a lettura
# riuscita) e lo comunica a Kuma:
#
#   status=up    lettura più recente di WATCH_MAX_AGE secondi
#   status=down  meteo fermo da più di WATCH_MAX_AGE secondi, o mai letto
#
# Se il Pi è spento o fuori rete non arriva nessun battito e Kuma avvisa lo
# stesso: un solo monitor copre sia il meteo fermo sia il Pi irraggiungibile.
#
# Uso:
#   ./scripts/weather-watch.sh
#
# Configurazione: /etc/piGarden.watch.conf (permessi 600: contiene il token)
#   KUMA_PUSH_URL   URL del monitor push, senza parametri
#                   (es. "https://kuma.example.com/api/push/<token>")
#   WATCH_MAX_AGE   secondi oltre i quali il meteo è considerato fermo
#                   (default: 10800, come NOT_IRRIGATE_IF_RAIN_ONLINE)
#
# Esempio di schedulazione (crontab -e), ogni 10 minuti:
#   */10 * * * * /home/pi/piGarden/scripts/weather-watch.sh 2>&1 | logger -t pigarden-watch
#
# Il monitor in Kuma va creato con un intervallo più lungo di quello del cron
# (es. 1800 s con cron ogni 10 minuti), così qualche battito perso per un buco
# di WiFi non basta a far scattare l'avviso.
#

set -u

WATCH_CONF="${PIGARDEN_WATCH_CONF:-/etc/piGarden.watch.conf}"
PIGARDEN_CONF="${PIGARDEN_CONF:-/etc/piGarden.conf}"

if [ ! -r "$WATCH_CONF" ]; then
	echo "weather-watch: configurazione $WATCH_CONF assente o non leggibile" >&2
	exit 1
fi
# shellcheck source=/dev/null
. "$WATCH_CONF"

if [ -z "${KUMA_PUSH_URL:-}" ]; then
	echo "weather-watch: KUMA_PUSH_URL non impostato in $WATCH_CONF" >&2
	exit 1
fi
WATCH_MAX_AGE="${WATCH_MAX_AGE:-10800}"
CURL="${CURL:-curl}"

# Solo le due variabili che servono, lette in una subshell per non
# importare tutta la configurazione di piGarden
read -r STATUS_DIR WEATHER_SERVICE < <(
	# shellcheck source=/dev/null
	. "$PIGARDEN_CONF" >/dev/null 2>&1
	echo "${STATUS_DIR:-} ${WEATHER_SERVICE:-}"
)

if [ "${WEATHER_SERVICE:-}" = "none" ]; then
	status=up
	msg="meteo online disattivato (WEATHER_SERVICE=none)"
elif [ -z "${STATUS_DIR:-}" ]; then
	status=down
	msg="STATUS_DIR non trovato in $PIGARDEN_CONF"
else
	f="$STATUS_DIR/last_weather_online"
	if [ ! -f "$f" ]; then
		status=down
		msg="nessuna lettura meteo ($f assente)"
	else
		age=$(( $(date +%s) - $(stat -c %Y "$f") ))
		if [ "$age" -le "$WATCH_MAX_AGE" ]; then
			status=up
			msg="meteo letto $(( age / 60 )) min fa"
		else
			status=down
			msg="meteo fermo da $(( age / 3600 )) h $(( age % 3600 / 60 )) min: il blocco per pioggia online usa un dato vecchio"
		fi
	fi
fi

if ! $CURL -fsS --connect-timeout 10 --max-time 20 -o /dev/null -G "$KUMA_PUSH_URL" \
		--data-urlencode "status=$status" --data-urlencode "msg=$msg"; then
	echo "weather-watch: invio a Kuma fallito ($status: $msg)" >&2
	exit 1
fi

# In caso di meteo fermo resta una traccia anche nel journal del Pi
[ "$status" = "down" ] && echo "weather-watch: $msg"
exit 0
