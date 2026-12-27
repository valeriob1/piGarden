#
# Esegue l'escape dei metacaratteri delle basic regular expression, cosi' un valore
# arbitrario (es. l'alias di un'elettrovalvola) puo' essere incluso in sicurezza in un pattern grep
#
# $1	stringa da rendere sicura
#
function regex_escape {
	echo "$1" | $SED -e 's/[][\.^$*]/\\&/g'
}

#
# Copia il crontab dell'utente in TMP_CRON_FILE. Se la lettura fallisce ritorna 1: proseguire
# vorrebbe dire riscrivere il crontab a partire da un file vuoto, perdendo tutte le programmazioni
#
function cron_read {
	local err
	err=$(LC_ALL=C $CRONTAB -l 2>&1 > "$TMP_CRON_FILE") && return 0
	# L'utente non ha ancora un crontab: non e' un errore
	[[ "$err" == *"no crontab for"* ]] && return 0
	rm -f "$TMP_CRON_FILE"
	echo "Failed to read crontab" >&2
	log_write "cron" "error" "Failed to read crontab: $err"
	return 1
}

#
# Elimina una tipoliga di schedulazione dal crontab dell'utente
# $1	tipologia del crontab
# $2	argomento della tipologia
#
function cron_del {

	local CRON_TYPE=$1
	local CRON_ARG=$2

	if [ -z "$CRON_TYPE" ]; then
		echo "Cron type is empty" >&2
		log_write "cron" "error" "Cron type is empty"
		return 1
	fi

	local CRON_ARG_RE=`regex_escape "$CRON_ARG"`

	lock || return 1

	cron_read || { unlock; return 1; }
	local START=`$GREP -n "^# START cron $CRON_TYPE $CRON_ARG_RE$" "$TMP_CRON_FILE"| $CUT -d : -f 1`
	local END=`$GREP -n "^# END cron $CRON_TYPE $CRON_ARG_RE$" "$TMP_CRON_FILE"| $CUT -d : -f 1`
	local re='^[0-9]+$'

	if ! [[ "$START" =~ $re ]] && ! [[ "$END" =~ $re ]] ; then
		echo "$1 $2 cron is not present" >&2
		rm -f "$TMP_CRON_FILE"
		unlock
		return
	fi
	if ! [[ $START =~ $re ]] ; then
  		echo "Cron start don't find" >&2
  		log_write "cron" "error" "Cron start don't find"
		rm -f "$TMP_CRON_FILE"
		unlock
		return 1
	fi
	if ! [[ $END =~ $re ]] ; then
  		echo "Cron end cron don't find" >&2
  		log_write "cron" "error" "Cron end cron don't find"
		rm -f "$TMP_CRON_FILE"
		unlock
		return 1
	fi
	if [ "$START" -gt "$END" ]; then
  		echo "Wrong position for start and end in cron" >&2
  		log_write "cron" "error" "Wrong position for start and end in cron"
		rm -f "$TMP_CRON_FILE"
		unlock
		return 1
	fi

	trigger_event "cron_del_before" "$1" "$2"
	# 'cat -s' comprime solo le righe vuote consecutive lasciate dalla cancellazione del blocco,
	# senza toccare eventuali righe duplicate (non vuote) altrove nel crontab
	# Un file alla volta e non una pipe: se un passaggio fallisce il crontab non viene toccato
	local TMP_CRON_FILE2="$TMP_CRON_FILE-2"
	$SED "$START,${END}d" "$TMP_CRON_FILE" > "$TMP_CRON_FILE2" &&
		cat -s "$TMP_CRON_FILE2" > "$TMP_CRON_FILE" &&
		$CRONTAB "$TMP_CRON_FILE"
	local rc=$?
	rm -f "$TMP_CRON_FILE" "$TMP_CRON_FILE2"
	unlock
	if [ "$rc" -ne 0 ]; then
		echo "Failed to write crontab" >&2
		log_write "cron" "error" "Failed to write crontab while deleting $CRON_TYPE $CRON_ARG"
		return 1
	fi
	trigger_event "cron_del_after" "$1" "$2"

}

#
# Aggiunge una schedulazione nel crontab dell'utente
# $1	tipologia del crontab
# $2	minuto
# $3	ora
# $4	giorno del mese
# $5	mese
# $6	giorno della settimana
# $7	argomento della tipologia
# $8	secondo argomento della tipologia
# $9	solo per open_in: orario esatto dell'avvio (epoch)
#
function cron_add {

	local CRON_TYPE=$1
	local CRON_M=$2
	local CRON_H=$3
	local CRON_DOM=$4
	local CRON_MON=$5
	local CRON_DOW=$6
	local CRON_ARG=$7
	local CRON_ARG2=$8
	local CRON_COMMAND=""
	local CRON_DISABLED=""
	local PATH_SCRIPT=`$READLINK -f "$DIR_SCRIPT/$NAME_SCRIPT"`
	local TMP_CRON_FILE2="$TMP_CRON_FILE-2"

	if [ -z "$CRON_TYPE" ]; then
		echo "Cron type is empty" >&2
		log_write "cron" "error" "Cron type is empty"
		return 1
	fi

	local CRON_ARG_RE=`regex_escape "$CRON_ARG"`

	lock || return 1

	cron_read || { unlock; return 1; }
	local START=`$GREP -n "^# START cron $CRON_TYPE $CRON_ARG_RE$" "$TMP_CRON_FILE"| $CUT -d : -f 1`
	local END=`$GREP -n "^# END cron $CRON_TYPE $CRON_ARG_RE$" "$TMP_CRON_FILE"| $CUT -d : -f 1`
	local re='^[0-9]+$'

	local NEW_CRON=0
	local PREVIOUS_CONTENT=""

	if ! [[ $START =~ $re ]] && ! [[ $END =~ $re ]] ; then
  		NEW_CRON=1
	else
		if ! [[ $START =~ $re ]] ; then
  			echo "Cron start don't find" >&2
  			log_write "cron" "error" "Cron start don't find"
			rm -f "$TMP_CRON_FILE"
			unlock
			return 1
		fi
		if ! [[ $END =~ $re ]] ; then
  			echo "Cron end cron don't find" >&2
  			log_write "cron" "error" "Cron end cron don't find"
			rm -f "$TMP_CRON_FILE"
			unlock
			return 1
		fi
		START=$(($START + 1))
		END=$(($END - 1))

		if [ "$START" -gt "$END" ]; then
  			echo "Wrong position for start and end in cron" >&2
  			log_write "cron" "error" "Wrong position for start and end in cron"
			rm -f "$TMP_CRON_FILE"
			unlock
			return 1
		fi

		PREVIOUS_CONTENT=`$SED -n "$START,${END}p" "$TMP_CRON_FILE"`

	fi

	case "$CRON_TYPE" in

		init)
			CRON_M="@reboot"
			CRON_H=""
			CRON_DOM=""
			CRON_MON=""
			CRON_DOW=""
			CRON_COMMAND="$PATH_SCRIPT init"
			;;

		start_socket_server)
			CRON_M="@reboot"
			CRON_H=""
			CRON_DOM=""
			CRON_MON=""
			CRON_DOW=""
			CRON_COMMAND="$PATH_SCRIPT start_socket_server force"
			;;

		check_rain_online)
			CRON_M="*/3"
			CRON_H="*"
			CRON_DOM="*"
			CRON_MON="*"
			CRON_DOW="*"
			CRON_COMMAND="$PATH_SCRIPT check_rain_online 2> /tmp/check_rain_online.err"
			;;

		check_rain_sensor)
			CRON_M="*"
			CRON_H="*"
			CRON_DOM="*"
			CRON_MON="*"
			CRON_DOW="*"
			CRON_COMMAND="$PATH_SCRIPT check_rain_sensor 2> /tmp/check_rain_sensor.err"
			;;

		close_all_for_rain)
			CRON_M="*/5"
			CRON_H="*"
			CRON_DOM="*"
			CRON_MON="*"
			CRON_DOW="*"
			CRON_COMMAND="$PATH_SCRIPT close_all_for_rain 2> /tmp/close_all_for_rain.err 1> /dev/null"
			;;

		open)
			CRON_COMMAND="$PATH_SCRIPT open $CRON_ARG"
			if [ "$CRON_ARG2" == "disabled" ]; then
				CRON_DISABLED="#"
			fi
			;;

		open_in)
			CRON_COMMAND="PIGARDEN_OPEN_AT=$9 $PATH_SCRIPT open $CRON_ARG $CRON_ARG2"
			PREVIOUS_CONTENT=""
			;;

		open_in_stop)
			CRON_COMMAND="$PATH_SCRIPT close $CRON_ARG"
			# Sostituisce la precedente in una sola scrittura: a valvola aperta non deve mai mancare
			PREVIOUS_CONTENT=""
			;;

		close)
			CRON_COMMAND="$PATH_SCRIPT close $CRON_ARG"
			if [ "$CRON_ARG2" == "disabled" ]; then
				CRON_DISABLED="#"
			fi
			;;

		*)
			echo "Wrong cron type: $CRON_TYPE" >&2
			log_write "cron" "error" "Wrong cron type: $CRON_TYPE"
			rm -f "$TMP_CRON_FILE"
			unlock
			return 1
			;;

	esac

	if [ "$NEW_CRON" -eq "0" ]; then
		START=$(($START - 1))
		END=$(($END + 1))
		$SED "$START,${END}d" "$TMP_CRON_FILE" > "$TMP_CRON_FILE2"
	else
		cat "$TMP_CRON_FILE" > "$TMP_CRON_FILE2"
	fi

	if [ "$NEW_CRON" -eq "1" ]; then
		echo "" >> "$TMP_CRON_FILE2"
	fi
	echo "# START cron $CRON_TYPE $CRON_ARG" >> "$TMP_CRON_FILE2"
	if [ -n "$PREVIOUS_CONTENT" ]; then
		echo "$PREVIOUS_CONTENT" >> "$TMP_CRON_FILE2"
	fi
	echo "$CRON_DISABLED$CRON_M $CRON_H $CRON_DOM $CRON_MON $CRON_DOW $CRON_COMMAND" >> "$TMP_CRON_FILE2"
	echo "# END cron $CRON_TYPE $CRON_ARG" >> "$TMP_CRON_FILE2"

	trigger_event "cron_add_before" "$CRON_TYPE" "$CRON_ARG" "$CRON_DISABLED$CRON_M $CRON_H $CRON_DOM $CRON_MON $CRON_DOW $CRON_COMMAND"
	local rc=1
	# Se manca l'ultima riga il file non e' stato scritto per intero (es. memoria piena)
	if [ "$(tail -n 1 "$TMP_CRON_FILE2")" == "# END cron $CRON_TYPE $CRON_ARG" ]; then
		$CRONTAB "$TMP_CRON_FILE2"
		rc=$?
	fi
	rm -f "$TMP_CRON_FILE" "$TMP_CRON_FILE2"
	unlock
	if [ "$rc" -ne 0 ]; then
		echo "Failed to write crontab" >&2
		log_write "cron" "error" "Failed to write crontab for $CRON_TYPE $CRON_ARG"
		return 1
	fi
	trigger_event "cron_add_after" "$CRON_TYPE" "$CRON_ARG" "$CRON_DISABLED$CRON_M $CRON_H $CRON_DOM $CRON_MON $CRON_DOW $CRON_COMMAND"

}

#
# Legge una tipoliga di schedulazione dal crontab dell'utente
# $1	tipologia del crontab
# $2	argomento della tipologia
#
function cron_get {

	local CRON_TYPE=$1
	local CRON_ARG=$2

	if [ -z "$CRON_TYPE" ]; then
		echo "Cron type is empty" >&2
		log_write "cron" "error" "Cron type is empty"
		return 1
	fi

	local CRON_ARG_RE=`regex_escape "$CRON_ARG"`

	cron_read || return 1
	local START=`$GREP -n "^# START cron $CRON_TYPE $CRON_ARG_RE$" "$TMP_CRON_FILE"| $CUT -d : -f 1`
	local END=`$GREP -n "^# END cron $CRON_TYPE $CRON_ARG_RE$" "$TMP_CRON_FILE"| $CUT -d : -f 1`
	local re='^[0-9]+$'

	local PREVIOUS_CONTENT=""

	if ! [[ $START =~ $re ]] && ! [[ $END =~ $re ]] ; then
  		PREVIOUS_CONTENT=""
	else
		if ! [[ $START =~ $re ]] ; then
  			echo "Cron start don't find" >&2
  			log_write "cron" "error" "Cron start don't find"
			rm -f "$TMP_CRON_FILE"
			return 1
		fi
		if ! [[ $END =~ $re ]] ; then
  			echo "Cron end cron don't find" >&2
  			log_write "cron" "error" "Cron end cron don't find"
			rm -f "$TMP_CRON_FILE"
			return 1
		fi
		START=$(($START + 1))
		END=$(($END - 1))

		if [ "$START" -gt "$END" ]; then
  			echo "Wrong position for start and end in cron" >&2
  			log_write "cron" "error" "Wrong position for start and end in cron"
			rm -f "$TMP_CRON_FILE"
			return 1
		fi

		PREVIOUS_CONTENT=`$SED -n "$START,${END}p" "$TMP_CRON_FILE"`
	fi

	rm -f "$TMP_CRON_FILE"
	echo "$PREVIOUS_CONTENT"

}

#
# Imposta il cron di inizializzazione della centralina
#
function set_cron_init {

	cron_del "init" 2> /dev/null
	cron_add "init"

}

#
# Elimina il cron di inizializzazione della centralina
#
function del_cron_init {

	cron_del "init"

}

#
# Imposta il cron per l'avvio del socket server
#
function set_cron_start_socket_server {

	cron_del "start_socket_server" 2> /dev/null
	cron_add "start_socket_server"

}

#
# Elimina il cron per l'avvio del socket server
#
function del_cron_start_socket_server {

	cron_del "start_socket_server"
}

#
# Imposta il cron che esegue il controllo di presenza pioggia tramite sensore
#
function set_cron_check_rain_sensor {

	cron_del "check_rain_sensor" 2> /dev/null
	cron_add "check_rain_sensor"
}

#
# Elimina il cron che esegue il controllo di presenza pioggia tramite sensore
#
function del_cron_check_rain_sensor {

	cron_del "check_rain_sensor"

}

#
# Imposta il cron che esegue il controllo di presenza pioggia tramite servizio online
#
function set_cron_check_rain_online {

	cron_del "check_rain_online" 2> /dev/null
	cron_add "check_rain_online"
}

#
# Elimina il cron che esegue il controllo di presenza pioggia tramite servizio online
#
function del_cron_check_rain_online {

	cron_del "check_rain_online"

}

#
# Imposta il cron che gestisce la chiusura delle elettrovalvole in caso di pioggia
#
function set_cron_close_all_for_rain {

	cron_del "close_all_for_rain" 2> /dev/null
	cron_add "close_all_for_rain"
}

#
# Elimina il cron che gestisce la chiusura delle elettrovalvole in caso di pioggia
#
function del_cron_close_all_for_rain {

	cron_del "close_all_for_rain"

}

#
# Verifica che l'alias di un'elettrovalvola esista, altrimenti registra l'errore e ritorna 1
# $1	alias da verificare
#
function require_alias_exists {
	local exists=`alias_exists "$1"`
	if [ "$exists" != "TRUE" ]; then
		log_write "cron" "error" "Alias $1 not found"
		echo "Alias $1 not found" >&2
		return 1
	fi
}

#
# Verifica i campi orari di una schedulazione, che arrivano anche dalla rete e finiscono nel crontab:
# senza controllo si potrebbe far eseguire un comando qualsiasi
# $1 .. $5	minuto, ora, giorno del mese, mese, giorno della settimana
#
function require_cron_fields {
	local field
	for field in "$1" "$2" "$3" "$4" "$5"
	do
		if ! [[ "$field" =~ ^[0-9A-Za-z*/,-]+$ ]]; then
			log_write "cron" "error" "Wrong cron time field: $field"
			echo "Wrong cron time field: $field" >&2
			return 1
		fi
	done
}

#
# Aggiunge una schedulazione cron per aprire una elettrovalvola
# $1	alias elettrovalvola
# $2	minuto cron
# $3	ora cron
# $4	giorno del mese cron
# $5	mese cron
# $6	giorno della settimana cron
# $7	disabled
#
function add_cron_open {

	require_alias_exists "$1" || return 1
	require_cron_fields "$2" "$3" "$4" "$5" "$6" || return 1

	cron_add "open" "$2" "$3" "$4" "$5" "$6" "$1" "$7"

}

#
# Cancella tutte le schedulazioni cron per aprire una elettrovalvola
# $1	alias elettrovalvola
#
function del_cron_open {

	require_alias_exists "$1" || return 1

	cron_del "open" "$1"

}

#
# Legge tutte le schedulazioni cron per aprire una elettrovalvola
# $1	alias elettrovalvola
#
function get_cron_open {

	require_alias_exists "$1" || return 1

	cron_get "open" "$1"

}

#
# Cancella tutte le schedulazioni cron per aprire/chiudere una elettrovalvola in modo ritardato
# $1	alias elettrovalvola
#
function del_cron_open_in {

	require_alias_exists "$1" || return 1

	cron_del "open_in" "$1" || return 1
	# A valvola aperta la chiusura programmata resta
	open_in_clean "$1"

}

#
# Legge tutte le schedulazioni cron per chiudere una elettrovalvola
# $1	alias elettrovalvola
#
function get_cron_close {

	require_alias_exists "$1" || return 1

	cron_get "close" "$1"

}

#
# Aggiunge una schedulazione cron per chiudere una elettrovalvola
# $1	alias elettrovalvola
# $2	minuto cron
# $3	ora cron
# $4	giorno del mese cron
# $5	mese cron
# $6	giorno della settimana cron
# $7	disabled
#
function add_cron_close {

	require_alias_exists "$1" || return 1
	require_cron_fields "$2" "$3" "$4" "$5" "$6" || return 1

	cron_add "close" "$2" "$3" "$4" "$5" "$6" "$1" "$7"

}

#
# Cancella tutte le schedulazioni cron per chiudere una elettrovalvola
# $1	alias elettrovalvola
#
function del_cron_close {

	require_alias_exists "$1" || return 1

	cron_del "close" "$1"

}

#
# Disabilita o riattiva tutte le schedulazioni di apertura e chiusura elettrovalvole
# $1	"disabled" per disabilitare le schedulazioni, stringa vuota per riattivarle
#
# Le righe disabilitate qui portano in fondo un segno: si riattivano solo quelle, non le schedulazioni
# che l'utente aveva disabilitato una per una. In fondo e non all'inizio perche' piGardenWeb legge i primi campi
#
function cron_set_all_open_close_enabled {

	# Righe fra i marcatori START e END delle sole schedulazioni open e close (non open_in)
	local block='/^# START cron \(open\|close\) /,/^# END cron \(open\|close\) /'
	local mark=' # suspended'
	local edit="s/^#\(.*\)$mark\$/\1/"
	if [ "$1" == "disabled" ]; then
		edit="/^#/!s/^..*/#&$mark/"
	fi

	# Un solo passaggio su tutto il crontab: togliere e rimettere le schedulazioni una a una
	# le farebbe perdere se il lavoro si interrompe a meta'
	local TMP_CRON_FILE2="$TMP_CRON_FILE-2"
	lock || return 1
	cron_read || { unlock; return 1; }
	$SED "$block{$edit}" "$TMP_CRON_FILE" > "$TMP_CRON_FILE2" && $CRONTAB "$TMP_CRON_FILE2"
	local rc=$?
	rm -f "$TMP_CRON_FILE" "$TMP_CRON_FILE2"
	unlock
	if [ "$rc" -ne 0 ]; then
		log_write "cron" "error" "Failed to write crontab"
		return 1
	fi

}

#
# Disabilita tutte le schedulazioni di apertura e chiusura elettrovalvole
#
function cron_disable_all_open_close {
	cron_set_all_open_close_enabled "disabled"
}

#
# Attiva tutte le schedulazioni di apertura e chiusura elettrovalvole
#
function cron_enable_all_open_close {
	cron_set_all_open_close_enabled ""
}
