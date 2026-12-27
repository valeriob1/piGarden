# Programmazioni nel crontab

function righe { grep -c "$1" "$FAKE/crontab"; }
function base {
	printf '# riga mia\n0 1 * * * /altro/comando\n' > "$FAKE/crontab"
	pg add_cron_open Retro_SX 30 4 '1-31/2' '4,5' '*' > /dev/null 2>&1
	pg add_cron_open Retro_SX 30 4 '1-31/2' 9 '*' > /dev/null 2>&1
	pg add_cron_close Retro_SX 40 4 '1-31/2' '4,5' '*' > /dev/null 2>&1
	pg set_cron_check_rain_online > /dev/null 2>&1
}

function test_cron_aggiunge_e_toglie {
	base
	eq "$(righe 'open Retro_SX$')" 4 "due marcatori e due righe"
	has "$(cat "$FAKE/crontab")" '^30 4 1-31/2 4,5 \* .*/piGarden.sh open Retro_SX$'
	pg del_cron_open Retro_SX > /dev/null 2>&1
	eq "$(righe 'open Retro_SX')" 0; eq "$(righe 'close Retro_SX')" 3; eq "$(righe '/altro/comando')" 1
}
function test_cron_primo_crontab { rm -f "$FAKE/crontab"; pg add_cron_open Retro_SX 1 2 '*' '*' '*' > /dev/null 2>&1; eq $? 0; eq "$(righe 'open Retro_SX$')" 3; }
function test_cron_get { base; eq "$(pg get_cron_open Retro_SX | wc -l)" 2; }

# Se "crontab -l" fallisce non si deve riscrivere il crontab: andrebbe perso tutto
function test_cron_lettura_fallita_non_cancella_tutto {
	base; local prima; prima=$(cat "$FAKE/crontab")
	touch "$FAKE/crontab.broken"
	pg add_cron_open Davanti 1 2 '*' '*' '*' > /dev/null 2>&1; eq $? 1
	pg del_cron_open Retro_SX > /dev/null 2>&1
	pg open_in 5 5 Davanti > /dev/null 2>&1
	rm "$FAKE/crontab.broken"
	eq "$(cat "$FAKE/crontab")" "$prima"
}

function test_cron_disattiva_e_riattiva {
	base; local prima; prima=$(sort "$FAKE/crontab" | grep -v '^$')
	pg open_in 60 5 Davanti > /dev/null 2>&1; pg del_cron_open_in Davanti > /dev/null 2>&1
	printf 'utente\nsegreta\nclose_all disable_scheduling\n' | pg socket_server_command > /dev/null 2>&1
	eq "$(grep -c '^#30 4\|^#40 4' "$FAKE/crontab")" 3
	eq "$(grep -c '^30 4\|^40 4' "$FAKE/crontab")" 0
	eq "$(grep -c '^\*/3 .*check_rain_online' "$FAKE/crontab")" 1 "il meteo resta attivo"
	sock cron_enable_all_open_close > /dev/null
	eq "$(sort "$FAKE/crontab" | grep -v '^$')" "$prima"
}
# Un solo passaggio: se si interrompe a meta' le programmazioni non devono andare perse
function test_cron_disattiva_con_una_sola_scrittura {
	base; rm -f "$FAKE/crontab.log"
	sock close_all disable_scheduling > /dev/null
	eq "$(grep -vc '^-l' "$FAKE/crontab.log")" 1 "scritture del crontab"
}
function test_cron_disattiva_due_volte { base; sock close_all disable_scheduling > /dev/null; sock close_all disable_scheduling > /dev/null; eq "$(grep -c '^##' "$FAKE/crontab")" 0; }

function test_cron_rifiuta_campi_pericolosi {
	base; local prima; prima=$(cat "$FAKE/crontab")
	pg add_cron_open Retro_SX '@reboot' 'touch${IFS}/tmp/x;#' '*' '*' '*' > /dev/null 2>&1; eq $? 1
	pg add_cron_open Retro_SX 1 2 '*' '*' '*;id' > /dev/null 2>&1; eq $? 1
	pg add_cron_close Retro_SX 1 2 '*' '*' '' > /dev/null 2>&1; eq $? 1
	eq "$(cat "$FAKE/crontab")" "$prima"
}
function test_cron_accetta_nomi { pg add_cron_open Retro_SX '*/5' '1,2-4' '*' jan mon > /dev/null 2>&1; eq $? 0; }
function test_cron_alias_inesistente { pg add_cron_open Boh 1 2 3 4 5 > /dev/null 2>&1; eq $? 1; }

# "Riattiva tutto" non deve riaccendere quello che l'utente aveva spento a mano
function test_cron_riattiva_solo_quelle_sospese {
	base; pg add_cron_open Davanti 15 5 '*' '*' '*' disabled > /dev/null 2>&1
	local prima; prima=$(cat "$FAKE/crontab")
	sock close_all disable_scheduling > /dev/null; sock close_all disable_scheduling > /dev/null
	eq "$(grep -c '^[0-9].* \(open\|close\) ' "$FAKE/crontab")" 0 "tutte sospese"
	is_json "$(sock status get_cron)"
	sock cron_enable_all_open_close > /dev/null; eq "$(cat "$FAKE/crontab")" "$prima"
	sock cron_enable_all_open_close > /dev/null; eq "$(cat "$FAKE/crontab")" "$prima" "seconda riattivazione"
}
function test_cron_disattivazione_fallita_avvisa {
	base; pg open Davanti > /dev/null 2>&1; touch "$FAKE/crontab.readonly"
	local j; j=$(sock close_all disable_scheduling); is_json "$j"; is_closed 25 3
	eq "$(jq -r .success <<< "$j")" ""; has "$(jq -r .warning <<< "$j")" "schedules are still ACTIVE"
}
