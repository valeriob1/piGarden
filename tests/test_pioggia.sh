# Pioggia: meteo in rete, sensore, chiusura automatica

function meteo { jq -c ".current.weather_code=$1" "$FAKE/weather.json" > "$FAKE/w" && mv "$FAKE/w" "$FAKE/weather.json"; }

function test_pioggia_online_blocca_apertura {
	raining; pg open Retro_SX > /dev/null 2>&1; is_closed 10 1
	pg open Retro_SX force > /dev/null 2>&1; is_open 10 1 2
}
function test_pioggia_vecchia_non_blocca {
	echo $(($(date +%s) - 10900)) > "$FAKE/state/last_rain_online"
	pg open Retro_SX > /dev/null 2>&1; is_open 10 1
}
function test_pioggia_sensore_blocca { echo 0 > "$FAKE/pins/7"; pg open Retro_SX > /dev/null 2>&1; is_closed 10 1; }
function test_norain_apre_comunque { conf EV1_NORAIN=1; raining; pg open Retro_SX > /dev/null 2>&1; is_open 10 1; }

function test_pioggia_chiude_le_aperte_ma_non_le_forzate {
	pg open Retro_SX > /dev/null 2>&1; pg open Davanti force > /dev/null 2>&1
	raining; pg close_all_for_rain > /dev/null 2>&1
	is_closed 10 1; is_open 25 3 2
}

# Un file svuotato da un'interruzione di corrente non deve sembrare pioggia
function test_file_pioggia_vuoto {
	local c; for c in '' 'abc'; do
		echo "$c" > "$FAKE/state/last_rain_online"; echo "$c" > "$FAKE/state/last_rain_sensor"
		pg open Retro_SX > /dev/null 2>&1; is_open 10 1
		pg close_all_for_rain > /dev/null 2>&1; is_open 10 1
		pg close Retro_SX > /dev/null 2>&1
	done
}

function test_meteo_pioggia {
	local c; for c in 51 61 65 71 80 95 99; do
		rm -f "$FAKE/state/last_rain_online"; meteo $c; pg check_rain_online > /dev/null 2>&1
		[ -s "$FAKE/state/last_rain_online" ] || { echo "    codice $c: pioggia non riconosciuta"; BAD=1; }
	done
}
function test_meteo_sereno {
	local c; for c in 0 1 2 3 45 48; do
		meteo $c; pg check_rain_online > /dev/null 2>&1
		[ ! -e "$FAKE/state/last_rain_online" ] || { echo "    codice $c: falsa pioggia"; BAD=1; }
	done
	is_json "$(cat "$FAKE/state/last_weather_online")"
}
function test_meteo_risposta_rotta {
	local r; for r in '' '{"cur' '<html>' '{"error":true}' '{"current":{}}'; do
		echo "$r" > "$FAKE/weather.json"; pg check_rain_online > /dev/null 2>&1
		[ ! -e "$FAKE/state/last_rain_online" ] || { echo "    falsa pioggia con '$r'"; BAD=1; }
	done
	has "$(cat "$FAKE/log")" "failed read online data"
}

function test_umidita_chiude {
	conf SENSOR_TOTAL=1; conf SENSOR1_ALIAS=Prato; conf EV1_SENSOR_ALIAS=Prato; conf EV1_SENSOR_MOISTURE=50; conf EV1_SENSOR_MOISTURE_AUTOCLOSE=1
	pg sensor_status_set Prato moisture 20 > /dev/null 2>&1; pg open Retro_SX > /dev/null 2>&1; is_open 10 1
	pg sensor_status_set Prato moisture 80 > /dev/null 2>&1; pg close_all_for_rain > /dev/null 2>&1; is_closed 10 1
	pg open Retro_SX > /dev/null 2>&1; is_closed 10 1
}
function test_piu_sensori_che_valvole {
	conf EV_TOTAL=1; conf SENSOR_TOTAL=2; conf SENSOR1_ALIAS=Uno; conf SENSOR2_ALIAS=Due
	pg sensor_status_set Due moisture 33 > /dev/null 2>&1; eq "$(pg sensor_status Due moisture)" 33
}
function test_sensore_senza_lettura {
	conf SENSOR_TOTAL=1; conf SENSOR1_ALIAS=Prato; conf EV1_SENSOR_ALIAS=Prato; conf EV1_SENSOR_MOISTURE=50; conf EV1_SENSOR_MOISTURE_AUTOCLOSE=1
	pg open Retro_SX > /dev/null 2>&1; is_open 10 1
	raining; pg close_all_for_rain > /dev/null 2>&1; is_closed 10 1
}
function test_reset_pioggia {
	mkdir "$FAKE/events/reset_last_rain_online_timestamp_after"; printf '#!/bin/sh\ntouch %s/fatto\n' "$FAKE" > "$FAKE/events/reset_last_rain_online_timestamp_after/x"; chmod +x "$FAKE"/events/*/x
	raining; pg reset_last_rain_online_timestamp > /dev/null 2>&1
	[ ! -e "$FAKE/state/last_rain_online" ] && [ -e "$FAKE/fatto" ] || { echo "    evento _after mancante"; BAD=1; }
}
# Il valore finisce nel json di stato
function test_sensore_solo_numeri {
	conf SENSOR_TOTAL=1; conf SENSOR1_ALIAS=Prato
	local v; for v in 33 21.5 -4; do sock sensor_status_set Prato moisture "$v" > /dev/null; eq "$(pg sensor_status Prato moisture)" "$v"; done
	for v in '5"x' '\' '5,"a":1' 'abc'; do
		is_json "$(sock sensor_status_set Prato moisture "$v")"; is_json "$(sock status)"; eq "$(pg sensor_status Prato moisture)" -4
	done
}
