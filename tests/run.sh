#!/bin/bash
#
# Test di piGarden. Non tocca valvole, crontab ne' stato veri: gpio, crontab e curl sono finti
# (tests/fakebin) e ogni prova gira in una cartella temporanea propria.
#
#   tests/run.sh [filtro]	esegue tutte le prove, o solo quelle il cui nome contiene il filtro
#
# Servono bash 4+, jq e i comandi GNU: gira sul Raspberry o in un container Debian, non sul Mac.
#
# PG_ROOT=/percorso		prova un'altra copia di piGarden (es. una versione precedente)

TESTS_DIR=$(cd "$(dirname "$0")" && pwd)
PG_ROOT=${PG_ROOT:-$(dirname "$TESTS_DIR")}
FILTER=$1
PASS=0
FAIL=0

# Senza questa deviazione la prova userebbe /etc/piGarden.conf e quindi le valvole vere
if ! grep -q 'PIGARDEN_CONFIG' "$PG_ROOT/piGarden.sh"; then
	echo "piGarden.sh non supporta PIGARDEN_CONFIG: mi fermo per non comandare l'impianto vero" >&2
	exit 2
fi

function setup {
	FAKE=$(mktemp -d)
	mkdir "$FAKE/pins" "$FAKE/state" "$FAKE/events" "$FAKE/run"
	printf '{"current":{"weather_code":0,"is_day":1,"time":%s,"wind_direction_10m":90,"temperature_2m":20},"timezone":"Europe/Rome"}' "$(date +%s)" > "$FAKE/weather.json"
	echo 1 > "$FAKE/pins/7"
	cat > "$FAKE/conf" <<-CONF
		LOG_FILE="$FAKE/log"
		LOG_FILE_MAX_SIZE=1048576
		LOG_URL=""
		LOG_OUTPUT_DRV_FILE="$FAKE/drv.log"
		STATUS_DIR="$FAKE/state"
		EVENT_DIR="$FAKE/events"
		GPIO="$TESTS_DIR/fakebin/gpio"
		CRONTAB="$TESTS_DIR/fakebin/crontab"
		CURL="$TESTS_DIR/fakebin/curl"
		JQ="$(command -v jq)"
		WC=wc; GZIP=gzip; MV=mv; TR=tr; CUT=cut; GREP=grep; SED=sed; READLINK=readlink; STAT=stat
		MOSQUITTO_PUB=true
		TCPSERVER=true
		EV_MONOSTABLE=1
		SUPPLY_GPIO_1=2
		SUPPLY_GPIO_2=3
		SUPPLY_GPIO_POS=0
		SUPPLY_GPIO_NEG=1
		RELE_GPIO_CLOSE=0
		RELE_GPIO_OPEN=1
		RAIN_GPIO=7
		RAIN_GPIO_STATE=0
		EV_TOTAL=3
		EV1_ALIAS=Retro_SX; EV1_GPIO=10
		EV2_ALIAS=Retro_DX; EV2_GPIO=9
		EV3_ALIAS=Davanti; EV3_GPIO=25
		WEATHER_SERVICE=openmeteo
		OPENMETEO_LATITUDE=44; OPENMETEO_LONGITUDE=8; OPENMETEO_CITY=Prova; OPENMETEO_TZ=Europe/Rome
		NOT_IRRIGATE_IF_RAIN_ONLINE=10800
		NOT_IRRIGATE_IF_RAIN_SENSOR=86400
		TCPSERVER_IP=127.0.0.1
		TCPSERVER_PORT=8084
		TCPSERVER_USER=utente
		TCPSERVER_PWD=segreta
		NO_SEND_IDENTIFIER=1
		MQTT_ENABLE=0
	CONF
	export FAKE PIGARDEN_CONFIG="$FAKE/conf" PIGARDEN_TMP="$FAKE/run"
	pg init > /dev/null 2>&1
	rm -f "$FAKE/gpio.log"
}

function conf { echo "$1" >> "$FAKE/conf"; }
function pg { "$PG_ROOT/piGarden.sh" "$@"; }
# Invia un comando come farebbe piGardenWeb
function sock { printf 'utente\nsegreta\n%s\r\n' "$*" | TCPREMOTEIP=127.0.0.1 pg socket_server_command 2> /dev/null; }
function pin { cat "$FAKE/pins/$1"; }
function state { cat "$FAKE/state/ev$1" 2> /dev/null; }
function raining { date +%s > "$FAKE/state/last_rain_online"; }

function eq { [ "$1" = "$2" ] || { echo "    atteso '$2', trovato '$1' ${3:+($3)}"; BAD=1; }; }
function has { grep -qE -- "$2" <<< "$1" || { echo "    '$2' non trovato in: ${1:0:300}"; BAD=1; }; }
function hasnt { ! grep -qE -- "$2" <<< "$1" || { echo "    '$2' non doveva esserci in: ${1:0:300}"; BAD=1; }; }
function is_json { jq -e . > /dev/null 2>&1 <<< "$1" || { echo "    JSON non valido: '${1:0:300}'"; BAD=1; }; }
# Valvola aperta: rele' eccitato (piedino a 0) e stato 1; chiusa: piedino a 1 e stato 0
function is_open { eq "$(pin $1)" 0 "piedino $1"; eq "$(state $2)" "${3:-1}" "stato ev$2"; }
function is_closed { eq "$(pin $1)" 1 "piedino $1"; eq "$(state $2)" 0 "stato ev$2"; }

for f in "$TESTS_DIR"/test_*.sh; do . "$f"; done

for t in $(declare -F | awk '{print $3}' | grep '^test_' | grep -- "$FILTER"); do
	BAD=0
	setup
	$t
	wait
	rm -rf "$FAKE"
	if [ "$BAD" = 0 ]; then PASS=$((PASS + 1)); echo "ok   $t"; else FAIL=$((FAIL + 1)); echo "FAIL $t"; fi
done

echo
echo "$PASS riuscite, $FAIL fallite"
[ "$FAIL" = 0 ]
