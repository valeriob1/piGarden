# Apertura e chiusura

function test_init_chiude_tutto {
	echo 0 > "$FAKE/pins/10"; echo 1 > "$FAKE/state/ev1"
	pg init > /dev/null 2>&1
	is_closed 10 1; is_closed 9 2; is_closed 25 3
}

function test_init_scrive_prima_di_mettere_in_uscita {
	pg init > /dev/null 2>&1
	eq "$(grep -E ' 10( |$)' "$FAKE/gpio.log" | head -2 | paste -sd,)" "write 10 1,mode 10 out" "altrimenti il rele' scatta all'avvio"
}

function test_apre_e_chiude {
	pg open Retro_SX > /dev/null 2>&1; is_open 10 1
	is_closed 9 2; is_closed 25 3
	pg close Retro_SX > /dev/null 2>&1; is_closed 10 1
}

function test_apre_forzata { pg open Davanti force > /dev/null 2>&1; is_open 25 3 2; }

function test_chiude_due_volte {
	pg close Davanti > /dev/null 2>&1; eq $? 0; is_closed 25 3
}

function test_alias_inesistente {
	pg open Boh > /dev/null 2>&1; eq $? 1
	eq "$(cat "$FAKE/gpio.log" 2> /dev/null | grep -c write)" 0
}

function test_close_all {
	pg open Retro_SX > /dev/null 2>&1; pg open Davanti force > /dev/null 2>&1
	pg close_all > /dev/null 2>&1; eq $? 0
	is_closed 10 1; is_closed 25 3
}

function test_close_all_force_chiude_anche_se_lo_stato_dice_chiusa {
	echo 0 > "$FAKE/pins/9"
	pg close_all force > /dev/null 2>&1; is_closed 9 2
}

# Il vero gpio esce con 0 anche se il piedino non risponde: conta solo la rilettura
function test_chiusura_fallita_non_risulta_chiusa {
	pg open Retro_SX > /dev/null 2>&1
	echo 10 > "$FAKE/gpio.stuck"
	pg close Retro_SX > /dev/null 2>&1; eq $? 1
	eq "$(state 1)" 1 "la valvola e' ancora aperta"
	has "$(cat "$FAKE/log")" "error.*Retro_SX"
}

function test_chiusura_con_gpio_mancante {
	pg open Retro_SX > /dev/null 2>&1
	touch "$FAKE/gpio.broken"; echo 10 > "$FAKE/gpio.stuck"
	pg close Retro_SX > /dev/null 2>&1; eq $? 1
	eq "$(state 1)" 1
}

function test_apertura_fallita_non_risulta_aperta {
	echo 10 > "$FAKE/gpio.stuck"
	pg open Retro_SX > /dev/null 2>&1; eq $? 1
	eq "$(state 1)" 0
}

function test_close_all_segnala_il_fallimento {
	pg open Retro_SX > /dev/null 2>&1; pg open Davanti > /dev/null 2>&1
	echo 10 > "$FAKE/gpio.stuck"
	pg close_all > /dev/null 2>&1; eq $? 1
	is_closed 25 3
}

# Un lock rimasto da un processo ucciso non deve far perdere la chiusura
function test_lock_orfano_non_perde_la_chiusura {
	pg open Retro_SX > /dev/null 2>&1
	mkdir "$FAKE/run/piGarden.dir.lock"; touch "$FAKE/run/piGarden.lock"
	local t0=$SECONDS
	timeout 60 "$PG_ROOT/piGarden.sh" close Retro_SX > /dev/null 2>&1
	is_closed 10 1
	[ $((SECONDS - t0)) -lt 5 ] || { echo "    ha aspettato $((SECONDS - t0)) s"; BAD=1; }
}

function test_lock_occupato_chiude_comunque {
	pg open Retro_SX > /dev/null 2>&1
	touch "$FAKE/run/piGarden.lock"
	flock "$FAKE/run/piGarden.lock" sleep 30 & local p=$!
	sleep 0.3
	timeout 25 "$PG_ROOT/piGarden.sh" close Retro_SX > /dev/null 2>&1
	is_closed 10 1
	kill $p 2> /dev/null; pkill -P $p 2> /dev/null
}

function test_lock_occupato_non_apre {
	touch "$FAKE/run/piGarden.lock"
	flock "$FAKE/run/piGarden.lock" sleep 30 & local p=$!
	sleep 0.3
	timeout 25 "$PG_ROOT/piGarden.sh" open Retro_SX > /dev/null 2>&1; eq $? 1
	is_closed 10 1
	kill $p 2> /dev/null; pkill -P $p 2> /dev/null
}

function test_stato_corrotto_viene_chiuso {
	echo 0 > "$FAKE/pins/10"; : > "$FAKE/state/ev1"
	pg close_all > /dev/null 2>&1
	is_closed 10 1
}

function test_comandi_insieme {
	local i; for i in Retro_SX Retro_DX Davanti; do pg open $i > /dev/null 2>&1 & done; wait
	is_open 10 1; is_open 9 2; is_open 25 3
	for i in Retro_SX Retro_DX Davanti; do pg close $i > /dev/null 2>&1 & done; wait
	is_closed 10 1; is_closed 9 2; is_closed 25 3
}

function test_evento_blocca_apertura {
	mkdir "$FAKE/events/ev_open_before"; printf '#!/bin/sh\nexit 3\n' > "$FAKE/events/ev_open_before/no"; chmod +x "$FAKE/events/ev_open_before/no"
	pg open Retro_SX > /dev/null 2>&1; is_closed 10 1
}

# open_in
function test_open_in_subito {
	pg open_in 0 10 Retro_SX > /dev/null 2>&1; is_open 10 1
	has "$(cat "$FAKE/crontab")" "piGarden.sh close Retro_SX"
	hasnt "$(cat "$FAKE/crontab")" "piGarden.sh open Retro_SX"
	pg close Retro_SX > /dev/null 2>&1
	hasnt "$(cat "$FAKE/crontab")" "open_in_stop"
}

function test_open_in_ritardata {
	pg open_in 30 10 Retro_SX > /dev/null 2>&1; is_closed 10 1
	has "$(cat "$FAKE/crontab")" "piGarden.sh open Retro_SX"
	has "$(cat "$FAKE/crontab")" "piGarden.sh close Retro_SX"
}

function test_open_in_non_apre_se_non_puo_programmare_la_chiusura {
	touch "$FAKE/crontab.readonly"
	pg open_in 0 10 Retro_SX > /dev/null 2>&1; eq $? 1
	is_closed 10 1
}

function test_open_in_zeri_iniziali { pg open_in 08 09 Retro_SX > /dev/null 2>&1; eq $? 0; has "$(cat "$FAKE/crontab")" "open_in_stop Retro_SX"; }
function test_open_in_argomenti_errati {
	pg open_in x 5 Retro_SX > /dev/null 2>&1; eq $? 1
	pg open_in 0 0 Retro_SX > /dev/null 2>&1; eq $? 1
	pg open_in 0 5 > /dev/null 2>&1; eq $? 1
	pg open_in 0 5 Boh > /dev/null 2>&1; eq $? 1
	is_closed 10 1
}

function test_open_in_evento_blocca {
	mkdir "$FAKE/events/ev_open_in_before"; printf '#!/bin/sh\nexit 3\n' > "$FAKE/events/ev_open_in_before/no"; chmod +x "$FAKE/events/ev_open_in_before/no"
	pg open_in 0 5 Retro_SX > /dev/null 2>&1; is_closed 10 1
}

# Limite di apertura
function test_limite_apertura_spento_per_default {
	pg open Retro_SX > /dev/null 2>&1; touch -d '5 hours ago' "$FAKE/state/ev1"
	pg close_all_for_rain > /dev/null 2>&1; is_open 10 1
}
function test_limite_apertura {
	conf EV_MAX_OPEN_MINUTES=60
	pg open Retro_SX force > /dev/null 2>&1; pg open Davanti > /dev/null 2>&1
	touch -d '61 minutes ago' "$FAKE/state/ev1"; touch -d '59 minutes ago' "$FAKE/state/ev3"
	pg close_all_for_rain > /dev/null 2>&1
	is_closed 10 1; is_open 25 3
}

# Bistabili
function test_monostabile_della_singola_valvola {
	conf EV_MONOSTABLE=0; conf EV1_MONOSTABLE=1
	pg open Retro_SX > /dev/null 2>&1; is_open 10 1
	rm -f "$FAKE/gpio.log"; pg close Retro_SX > /dev/null 2>&1; is_closed 10 1
	hasnt "$(cat "$FAKE/gpio.log")" "write 10 0"
}
function test_bistabile {
	conf EV_MONOSTABLE=0
	pg open Retro_SX > /dev/null 2>&1
	eq "$(grep -c 'write 10' "$FAKE/gpio.log")" 2 "impulso"; eq "$(pin 2)" 0; eq "$(pin 10)" 1; eq "$(state 1)" 1
	pg close Retro_SX > /dev/null 2>&1; eq "$(pin 2)" 1; eq "$(state 1)" 0
}

# Tutte le uscite di stato
function test_json_status {
	local j; j=$(pg json_status get_cron get_cron_open_in); is_json "$j"
	eq "$(jq -r '.zones.Davanti.state' <<< "$j")" 0
	pg open Davanti > /dev/null 2>&1
	eq "$(pg json_status | jq -r '.zones.Davanti.state')" 1
}
function test_json_status_meteo_corrotto {
	for x in '' '{"weather":"Cl' '   ' 'null'; do
		echo "$x" > "$FAKE/state/last_weather_online"; is_json "$(pg json_status)"
	done
}
function test_comando_sconosciuto { pg boh > /dev/null; eq $? 1; }
