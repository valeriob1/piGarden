# Comandi ricevuti dalla rete

function test_socket_stato { local j; j=$(sock status); is_json "$j"; eq "$(jq -r .error.description <<< "$j")" ""; }
function test_socket_password_errata {
	local j; j=$(printf 'utente\nsbagliata\nopen Retro_SX\n' | pg socket_server_command 2> /dev/null)
	has "$j" "Bad socket server credentials"; is_closed 10 1
	hasnt "$(cat "$FAKE/log")" "sbagliata"
}
function test_socket_senza_credenziali { has "$(printf 'open Retro_SX\n' | pg socket_server_command 2> /dev/null)" "Bad socket"; is_closed 10 1; }
function test_socket_configurazione_a_meta { conf 'TCPSERVER_PWD=""'; has "$(sock open Retro_SX)" misconfigured; is_closed 10 1; }
function test_socket_apre_e_chiude {
	is_json "$(sock open Retro_SX)"; is_open 10 1
	is_json "$(sock close Retro_SX)"; is_closed 10 1
}
function test_socket_open_in { is_json "$(sock open_in 0 5 Retro_SX)"; is_open 10 1; }
function test_socket_open_in_force { sock open_in 5 5 Retro_SX force > /dev/null; has "$(cat "$FAKE/crontab")" "open Retro_SX force$"; }
function test_socket_open_in_force_non_inietta_comandi {
	# "force" finisce nel crontab: qualunque altro testo verrebbe eseguito da cron
	local f; for f in ';touch${IFS}/tmp/x' 'force;id' '$(id)' 'forse'; do
		is_json "$(sock open_in 5 5 Retro_SX "$f")"
		is_json "$(sock open_in 0 5 Retro_SX "$f")"
	done
	hasnt "$(cat "$FAKE/crontab" 2> /dev/null)" "Retro_SX"; is_closed 10 1
}
function test_socket_alias_inesistente_risponde {
	local c j; for c in 'open Boh' 'close Boh' 'open_in 0 5 Boh' 'del_cron_open_in Boh' 'sensor_status_set Boh moisture 5' 'status get_cron:Boh' 'open_in 0 5'; do
		j=$(sock "$c"); is_json "$j"; has "$j" '"error":\{"code"'
	done
}
function test_socket_comando_sconosciuto { has "$(sock rm -rf /)" "invalid command"; }
function test_socket_non_resta_appeso {
	local t0=$SECONDS
	{ printf 'utente\nsegreta\n'; sleep 40; } | timeout 30 "$PG_ROOT/piGarden.sh" socket_server_command > /dev/null 2>&1 &
	local p=$!; wait $p; local rc=$?
	[ $rc -ne 124 ] || { echo "    connessione muta ancora aperta dopo 30 s"; BAD=1; }
	pkill -f 'sleep 40' 2> /dev/null
}
function test_socket_avvisa_se_la_chiusura_fallisce {
	sock open Retro_SX > /dev/null; echo 10 > "$FAKE/gpio.stuck"
	has "$(sock close Retro_SX | jq -r .warning)" "."
}
function test_socket_non_scrive_fuori_dallo_stato {
	conf SENSOR_TOTAL=1; conf SENSOR1_ALIAS=Prato; mkdir "$FAKE/state/sensor1_x"
	sock sensor_status_set Prato 'x/../../fuori' 5 > /dev/null
	[ ! -e "$FAKE/fuori" ] || { echo "    ha scritto fuori da state/"; BAD=1; }
}
function test_socket_log_non_falsificabile {
	sock 'boh \\n01/01\\t\\tirrigate\\tinfo\\tfalso' > /dev/null
	eq "$(grep -c '^01/01' "$FAKE/log")" 0
}
function test_socket_cron {
	is_json "$(sock add_cron_open Retro_SX 30 4 '*' '*' '*')"
	has "$(sock status get_cron | jq -r .cron.open.Retro_SX)" '^30 4 \* \* \*'
}
