#!/bin/bash
#
# Bash script to manage an irrigation system built with a Raspberry Pi
# Author: david.bigagli@gmail.com
# Url: https://github.com/lejubila/piGarden
#

#
# Inizializza le elettrovalvole e l'alimentazione
#
function initialize {

	log_write "general" "info" "Run initialize"

	trigger_event "init_before" ""

	# Inizializza i driver gpio
        for drv in "${list_drv[@]}"
        do
		echo "$(date) drv_${drv}_init"
		drv_${drv}_init
        done &> "$LOG_OUTPUT_DRV_FILE"

	# Imposta l'alimentazione con voltaggio negativo e setta i gpio in scrittura per le elettrovalvole bistabili
	if [ "$EV_MONOSTABLE" != "1" ]; then
		drv_supply_bistable_init "$SUPPLY_GPIO_1" "$SUPPLY_GPIO_2"
	fi

	# Elimina tutti gli stati delle elettrovalvole preesistenti
	rm -f "$STATUS_DIR"/ev*

	# Inizializza i gpio delle elettrovalvole e ne chiude l'alimentazione
	for i in $(seq $EV_TOTAL)
	do
		local g=EV"$i"_GPIO
		drv_rele_init "${!g}"
		# Aperta finche' ev_close non ne conferma la chiusura: se il rele' non risponde, close_all e il
		# limite di apertura devono poterci riprovare
		ev_set_state $i 1
	done

	# Chiude tutte le elettrovalvole
	local failed=0
	for i in $(seq $EV_TOTAL)
	do
		local a=EV"$i"_ALIAS
		local al=${!a}
		ev_close $al || failed=1
	done

	# Inizializza il sensore di rilevamento pioggia
	if [ -n "$RAIN_GPIO" ]; then 
		drv_rain_sensor_init "$RAIN_GPIO"
		log_write "rain" "info" "Rain sensor initialized"
	else
		log_write "rain" "info" "Rain sensor not present"
	fi

	trigger_event "init_after" ""
	log_write "general" "info" "End initialize"

	return $failed

}

#
# Commuta un elettrovalvola nello stato aperto
# $1 alias elettrovalvola
# $2 se specificata la string "force" apre l'elettrovalvola anche se c'é pioggia
#
function ev_open {

	# Un'apertura rifiutata (pioggia, umidita', evento) esce con 0: chi deve distinguerla guarda qui
	EV_OPENED=0

	cron_del open_in $1 > /dev/null 2>&1

	# Dall'alias dell'elettrovalvola recupero il numero e dal numero recupero gpio da usare
	ev_alias2number $1
	local EVNUM=$?
	local g=`ev_number2gpio $EVNUM`
	local EVNORAIN=`ev_number2norain $EVNUM`
	local EV_IS_REMOTE_VAR=EV"$EVNUM"_REMOTE
	local EV_IS_REMOTE=${!EV_IS_REMOTE_VAR}
	local EV_IS_MONOSTABLE_VAR=EV"$EVNUM"_MONOSTABLE
	local EV_IS_MONOSTABLE=${!EV_IS_MONOSTABLE_VAR}

	if [ ! "$2" = "force" ]; then

		local moisture=$(ev_check_moisture $EVNUM)
		if [ $moisture -gt 0 ]; then
			message_write "warning" "solenoid not open because maximum soil moisture has been reached"
			trigger_event "ev_not_open_for_moisture" "$1" 
			log_write "irrigate" "warning" "Solenoid '$1' not open because maximum soil moisture has been reached"
			return
		fi

		if [ "$EVNORAIN" != "1" ]; then

			if [[ "$NOT_IRRIGATE_IF_RAIN_ONLINE" -gt 0 && -f $STATUS_DIR/last_rain_online ]]; then
				local last_rain=`cat $STATUS_DIR/last_rain_online`
				local now=`date +%s`
				local dif=0
				let "dif = now - last_rain"
				if [ $dif -lt $NOT_IRRIGATE_IF_RAIN_ONLINE ] && [ $moisture -ne 0 ]; then
					message_write "warning" "Solenoid not open for rain"
					trigger_event "ev_not_open_for_rain_online" "$1" 
					trigger_event "ev_not_open_for_rain" "$1" 
					log_write "irrigate" "warning" "Solenoid '$1' not open for rain (online check)"
					return
				fi
			fi

			check_rain_sensor
			if [[ "$NOT_IRRIGATE_IF_RAIN_SENSOR" -gt 0 && -f $STATUS_DIR/last_rain_sensor && $moisture -ne 0 ]]; then
				local last_rain=`cat $STATUS_DIR/last_rain_sensor`
				local now=`date +%s`
				local dif=0
				let "dif = now - last_rain"
				if [ $dif -lt $NOT_IRRIGATE_IF_RAIN_SENSOR ]; then
					message_write "warning" "Solenoid not open for rain"
					trigger_event "ev_not_open_for_rain_sensor" "$1" 
					trigger_event "ev_not_open_for_rain" "$1" 
					log_write "irrigate" "warning" "Solenoid '$1' not open for rain (sensor check)"
					return
				fi
			fi
		fi

	fi

	local state=1
	if [ "$2" = "force" ]; then
		state=2
	fi

	trigger_event "ev_open_before" "$1" "$2"
	if [ $? -ne 0 ]; then
		log_write "irrigate" "warning" "Solenoid '$1' not open due to external event"
		message_write 'warning' "Solenoid not open due to external event"
		mqtt_status
		return
	fi

	if ! lock; then
		log_write "irrigate" "error" "Solenoid '$1' not open: lock not available"
		message_write "warning" "Solenoid not open: system busy"
		return 1
	fi

	# Lo stato si scrive prima di aprire: se non e' scrivibile (memoria piena o in sola lettura) la valvola
	# risulterebbe chiusa, e ne' close_all ne' il limite di apertura la chiuderebbero
	ev_get_state $EVNUM
	local previous_state=$?
	local opened=`$STAT -c %Y "$STATUS_DIR/ev$EVNUM" 2> /dev/null`
	if [ "$previous_state" -eq 0 ] || [ -z "$opened" ]; then
		ev_set_state $EVNUM $state
	elif [ "$state" -ne "$previous_state" ]; then
		# Gia' aperta: resta valida l'ora della prima apertura, da cui si conta EV_MAX_OPEN_MINUTES
		ev_set_state $EVNUM $state && touch -d "@$opened" "$STATUS_DIR/ev$EVNUM"
	fi
	if [ $? -ne 0 ]; then
		unlock
		log_write "irrigate" "error" "Solenoid '$1' not open: unable to write its state"
		message_write "warning" "Solenoid not open: unable to write its state"
		return 1
	fi

	# Gestisce l'apertura dell'elettrovalvola in base alla tipologia (monostabile / bistabile) 
	local rc=0
	local monostable=1
	if [ "$EV_MONOSTABLE" == "1" ] || [ "$EV_IS_REMOTE" == "1" ] || [ "$EV_IS_MONOSTABLE" == "1" ]; then
		drv_rele_close "$g" || rc=1
	else
		monostable=0
		supply_positive
		drv_rele_close "$g" || rc=1
		sleep 1
		drv_rele_open "$g" || rc=1
	fi
	if [ "$rc" -ne 0 ]; then
		# Apertura a meta': prova a riportare il rele' a riposo, per non lasciare acqua aperta. Una monostabile
		# col rele' a riposo e' chiusa; negli altri casi lo stato resta "aperta", cosi' qualcuno riprova a chiudere
		drv_rele_open "$g" && [ "$monostable" -eq 1 ] && ev_set_state $EVNUM 0
		unlock
		log_write "irrigate" "error" "Solenoid '$1' not open: relay not responding"
		message_write "warning" "Solenoid not open: relay not responding"
		return 1
	fi

	EV_OPENED=1

	log_write "irrigate" "info" "Solenoid '$1' open"
	message_write "success" "Solenoid open"

	trigger_event "ev_open_after" "$1" "$2"

	unlock
}

#
# Commuta un elettrovalvola nello stato aperto
# $1 minute_start
# $2 minute_stop
# $3 alias elettrovalvola
# $4 se specificata la string "force" apre l'elettrovalvola anche se c'é pioggia
#
function ev_open_in {

	local minute_start=$1
	local minute_stop=$2
	local alias=$3
	local force=$4

	re='^[0-9]+$'
	if ! [[ $minute_start =~ $re ]] ; then
		echo -e "Time start of irrigation is wrong or not specified"
		message_write "warning" "Time start of irrigation is wrong or not specified"
		mqtt_status
		return 1
	fi
	if ! [[ $minute_stop =~ $re ]] ; then
		echo -e "Time stop of irrigation is wrong or not specified"
		message_write "warning" "Time stop of irrigation is wrong or not specified"
		mqtt_status
		return 1
	fi
	if [ $minute_stop -lt "1" ] ; then
		echo -e "Time stop of irrigation is wrong"
		message_write "warning" "Time stop of irrigation is wrong"
		mqtt_status
		return 1
	fi
	if [ "empty$alias" == "empty" ]; then
		echo -e "Alias solenoid not specified"
		message_write "warning" "Alias solenoid not specified"
		mqtt_status
		return 1
	fi

	# Finisce nel crontab, dove verrebbe eseguito dalla shell: si accetta solo "force" o niente
	if [ -n "$force" ] && [ "$force" != "force" ]; then
		echo -e "Wrong value for force"
		message_write "warning" "Wrong value for force"
		mqtt_status
		return 1
	fi

	ev_alias2number "$alias" > /dev/null 2>&1
	ev_get_state $?
	# La chiusura programmata e' una sola: un avvio futuro prenderebbe quella dell'apertura in corso
	if [ $? -gt 0 ] && [ "$((10#$minute_start))" -gt 0 ]; then
		log_write "irrigate" "warning" "Solenoid '$alias' not scheduled: it is already open"
		message_write "warning" "Delayed start not scheduled: solenoid is open"
		mqtt_status
		return 1
	fi

	trigger_event "ev_open_in_before" "$3" "$4" "$1" "$2"
	if [ $? -ne 0 ]; then
		log_write "irrigate" "warning" "Solenoid '$alias' not scheduled due to external event"
		message_write "warning" "Solenoid not open due to external event"
		mqtt_status
		return
	fi

	# 10#: senza, "08" e "09" sarebbero numeri ottali non validi
	minute_start=$((10#$minute_start + 1))
	minute_stop=$(($minute_start + 10#$minute_stop))
	local now=`date +%s`
	local start_epoch=$((now + minute_start * 60))
	local cron_start=`date -d "@$start_epoch" +"%M %H %d %m %u"`

	# Se il vecchio avvio non si puo' togliere ci si ferma: resta con la sua chiusura
	if ! cron_del open_in $alias > /dev/null 2>&1; then
		message_write "warning" "Unable to schedule the opening"
		mqtt_status
		return 1
	fi

	# Prima si programma la chiusura e solo dopo si apre: se il crontab non e' scrivibile
	# la valvola non deve restare aperta senza che nessuno la chiuda
	local cron_stop=`date -d "@$((now + minute_stop * 60))" +"%M %H %d %m %u"`
	if ! cron_add open_in_stop $cron_stop "$alias"; then
		message_write "warning" "Solenoid not open: unable to schedule the closing"
		mqtt_status
		return 1
	fi

	if [ "$minute_start" -eq "1" ]; then
		ev_open $alias $force || return 1
		if [ "$EV_OPENED" -ne 1 ]; then
			# Rifiutata: l'avviso l'ha gia' dato ev_open, la chiusura programmata non serve
			open_in_clean "$alias"
			return 0
		fi
		cron_start="- - - - -"
	elif ! cron_add open_in $cron_start "$alias" "$force" "$start_epoch"; then
		open_in_clean "$alias"
		message_write "warning" "Unable to schedule the opening"
		mqtt_status
		return 1
	fi

	message_write "success" "Scheduled start successfully performed"

	trigger_event "ev_open_in_after" "$3" "$4" "$cron_start" "$cron_stop"

}

#
# Toglie dal crontab la chiusura programmata da open_in, quando non serve piu'. Finche' c'e' un avvio
# ritardato da eseguire restano tutti e due: l'avvio senza la sua chiusura lascerebbe la valvola aperta
# $1 alias elettrovalvola
#
function open_in_clean {
	local entry
	entry=$(cron_get open_in "$1" 2> /dev/null) || return 1
	if [ -n "$entry" ]; then
		[[ "$entry" =~ PIGARDEN_OPEN_AT=([0-9]+) ]] || return 0
		[ `date +%s` -gt $((BASH_REMATCH[1] + OPEN_IN_TOLERANCE)) ] || return 0
		# Orario passato senza partire (es. centralina spenta): non deve partire un altro giorno
		cron_del open_in "$1" > /dev/null 2>&1 || return 1
	fi

	ev_alias2number "$1"
	ev_get_state $?
	[ $? -eq 0 ] || return 0
	cron_del open_in_stop "$1" > /dev/null 2>&1
}

#
# Annulla gli avvii ritardati non ancora partiti di tutte le elettrovalvole. Dove la valvola e' gia' aperta
# la chiusura programmata resta: la toglie ev_close, dopo aver chiuso davvero
#
function open_in_cancel_all {
	local failed=0
	local i
	for i in $(seq $EV_TOTAL)
	do
		local a=EV"$i"_ALIAS
		local al=${!a}
		local entry
		if ! entry=$(cron_get open_in "$al" 2> /dev/null); then
			failed=1
			continue
		fi
		[ -n "$entry" ] || continue
		if cron_del open_in "$al" > /dev/null 2>&1; then
			log_write "irrigate" "info" "Delayed start of solenoid '$al' cancelled"
			open_in_clean "$al"
		else
			failed=1
		fi
	done
	return $failed
}

#
# Verifica se un avvio ritardato, lanciato dal cron, va eseguito. Le sue righe indicano giorno del mese e
# giorno della settimana, che per cron sono alternativi: una riga rimasta scatterebbe anche in altri giorni.
# L'orario esatto arriva in PIGARDEN_OPEN_AT; senza, non e' un avvio ritardato e non c'e' nulla da verificare
# $1 alias elettrovalvola
#
function open_in_on_time {
	local open_at=$PIGARDEN_OPEN_AT
	# Vale solo per questa apertura, non per i comandi lanciati dagli script degli eventi
	unset PIGARDEN_OPEN_AT
	[[ "$open_at" =~ ^[0-9]+$ ]] || return 0

	local late=$((`date +%s` - open_at))
	if [ "$late" -gt "$OPEN_IN_TOLERANCE" ] || [ "$late" -lt -120 ]; then
		log_write "irrigate" "warning" "Solenoid '$1' not open: delayed start out of its time"
		open_in_clean "$1"
		return 1
	fi

	local stop
	if stop=$(cron_get open_in_stop "$1" 2> /dev/null) && [ -z "$stop" ]; then
		log_write "irrigate" "error" "Solenoid '$1' not open: delayed start without its closing"
		cron_del open_in "$1" > /dev/null 2>&1
		return 1
	fi
}

#
# Commuta un elettrovalvola nello stato chiuso
# $1 alias elettrovalvola
#
function ev_close {

	# Dall'alias dell'elettrovalvola recupero il numero e dal numero recupero gpio da usare
	ev_alias2number $1
	local EVNUM=$?
	local g=`ev_number2gpio $EVNUM`
	local EV_IS_REMOTE_VAR=EV"$EVNUM"_REMOTE
	local EV_IS_REMOTE=${!EV_IS_REMOTE_VAR}
	local EV_IS_MONOSTABLE_VAR=EV"$EVNUM"_MONOSTABLE
	local EV_IS_MONOSTABLE=${!EV_IS_MONOSTABLE_VAR}

	trigger_event "ev_close_before" "$1"

	# Chiudere e' l'operazione di sicurezza: si va avanti anche se il lock non si libera
	lock || log_write "irrigate" "warning" "Lock not available, closing solenoid '$1' anyway"

	# Gestisce la chiusura dell'elettrovalvola in base alla tipologia (monostabile / bistabile)
	local rc=1
	local attempt
	for attempt in 1 2 3
	do
		rc=0
		if [ "$EV_MONOSTABLE" == "1" ] || [ "$EV_IS_REMOTE" == "1" ] || [ "$EV_IS_MONOSTABLE" == "1" ]; then
			drv_rele_open "$g" || rc=1
		else
			supply_negative
			drv_rele_close "$g" || rc=1
			sleep 1
			drv_rele_open "$g" || rc=1
		fi
		[ "$rc" -eq 0 ] && break
		[ "$attempt" -lt 3 ] && sleep 1
	done
	if [ "$rc" -ne 0 ]; then
		unlock
		log_write "irrigate" "error" "Solenoid '$1' NOT closed: relay not responding"
		message_write "warning" "Solenoid NOT closed: relay not responding"
		mqtt_status
		return 1
	fi

	ev_set_state $EVNUM 0

	log_write "irrigate" "info" "Solenoid '$1' close"
	message_write "success" "Solenoid close"

	trigger_event "ev_close_after" "$1"

	unlock

	# La valvola e' chiusa: un crontab non scrivibile non e' un errore di chiusura
	open_in_clean "$1"
	return 0
}

#
# Imposta l'alimentazione delle elettrovalvole con voltaggio positivo
#
function supply_positive {
	drv_supply_positive "$SUPPLY_GPIO_1" "$SUPPLY_GPIO_2"
}

#
# Imposta l'alimentazione delle elettrovalvole con voltaggio negativo
#
function supply_negative {
	drv_supply_negative "$SUPPLY_GPIO_1" "$SUPPLY_GPIO_2"
}

#
# Scrive un messaggio nel file di log
# $1 type
# $2 level
# $3 log da scrivere
#
function log_write {
	if [ -e "$LOG_FILE" ]; then
		local actualsize=$($WC -c <"$LOG_FILE")
		if [ $actualsize -ge $LOG_FILE_MAX_SIZE ]; then
			$GZIP $LOG_FILE
			$MV $LOG_FILE.gz $LOG_FILE.`date +%Y%m%d%H%M`.gz	
		fi
	fi

	if [ -e "$LOG_OUTPUT_DRV_FILE" ]; then
		local actualsize=$($WC -c <"$LOG_OUTPUT_DRV_FILE")
		if [ $actualsize -ge $LOG_FILE_MAX_SIZE ]; then
			$GZIP $LOG_OUTPUT_DRV_FILE
			$MV $LOG_OUTPUT_DRV_FILE.gz $LOG_OUTPUT_DRV_FILE.`date +%Y%m%d%H%M`.gz	
		fi
	fi

	# printf e non echo -e: il messaggio puo' contenere testo arrivato dalla rete
	printf '%s\t\t%s\t%s\t%s\n' "`date`" "$1" "$2" "$3" >> $LOG_FILE

	log_send "$1" "$2" "`date '+%Y-%m-%d %H:%M:%S'`" "$3"

}

#
# Invia un log verso piGardenWeb
# $1 type
# $2 level
# $3 date time
# $4 messaggio
#
function log_send {

	if [[ -z "$LOG_URL" ]]; then
		return 0
	fi

	# Ogni campo va passato con il suo --data-urlencode: con un unico -d un
	# messaggio che contiene &, = o spazi spezzerebbe il body della POST.
	# L'url e' passato con --url e non come argomento posizionale perche'
	# $LOG_CURL_PARAM potrebbe contenere un'opzione che si mangia l'argomento
	# successivo (e' esattamente quello che faceva il vecchio esempio di
	# configurazione LOG_CURL_PARAM="--data-urlencode": curl usciva con
	# "no URL specified" e nessun log e' mai partito).
	# I timeout evitano che un piGardenWeb irraggiungibile lasci un curl
	# appeso per ogni riga di log.
	$CURL $LOG_CURL_PARAM \
		--connect-timeout "${LOG_CURL_CONNECT_TIMEOUT:-5}" \
		--max-time "${LOG_CURL_MAX_TIME:-15}" \
		--data-urlencode "api_token=$LOG_API_TOKEN" \
		--data-urlencode "type=$1" \
		--data-urlencode "level=$2" \
		--data-urlencode "datetime_log=$3" \
		--data-urlencode "message=$4" \
		--url "$LOG_URL" &> /dev/null &

}

#
# Verifica in primo piano l'invio dei log a piGardenWeb, stampando la
# risposta HTTP. log_send() gira in background scartando tutto l'output, per
# cui senza questo comando un token sbagliato, un permesso mancante o un url
# irraggiungibile restano completamente invisibili.
#
function log_test {

	if [[ -z "$LOG_URL" ]]; then
		echo "LOG_URL non e' impostato in $CONFIG_ETC: l'invio dei log a piGardenWeb e' disattivato."
		return 1
	fi

	echo "LOG_URL:          $LOG_URL"
	if [[ -z "$LOG_API_TOKEN" ]]; then
		# non stampiamo mai il token: e' una credenziale
		echo "LOG_API_TOKEN:    NON impostato"
	else
		echo "LOG_API_TOKEN:    impostato (${#LOG_API_TOKEN} caratteri)"
	fi
	echo "LOG_CURL_PARAM:   ${LOG_CURL_PARAM:-(vuoto)}"
	# vecchi piGarden.conf copiati dall'esempio hanno questa riga: e' l'errore
	# piu' comune, --data-urlencode si mangia l'opzione successiva
	if [[ "$LOG_CURL_PARAM" == *"--data-urlencode"* ]]; then
		echo ""
		echo "ATTENZIONE: LOG_CURL_PARAM contiene --data-urlencode. Quell'opzione"
		echo "vuole un argomento e si mangia l'opzione che la segue. Svuota la"
		echo "riga LOG_CURL_PARAM in $CONFIG_ETC: i campi sono gia' codificati."
	fi
	echo ""

	local http_code
	http_code=$($CURL $LOG_CURL_PARAM \
		--connect-timeout "${LOG_CURL_CONNECT_TIMEOUT:-5}" \
		--max-time "${LOG_CURL_MAX_TIME:-15}" \
		--silent --show-error \
		--write-out '\n--- http status: %{http_code}\n' \
		--data-urlencode "api_token=$LOG_API_TOKEN" \
		--data-urlencode "type=log_test" \
		--data-urlencode "level=info" \
		--data-urlencode "datetime_log=$(date '+%Y-%m-%d %H:%M:%S')" \
		--data-urlencode "message=test di invio log da $(hostname)" \
		--url "$LOG_URL")
	local vret=$?

	echo "$http_code"

	if [ $vret -ne 0 ]; then
		echo "curl e' uscito con codice $vret: piGardenWeb non e' raggiungibile a $LOG_URL"
		return 1
	fi

	# 201 = riga di log creata; qualsiasi altro codice e' un problema di
	# token (401), di permesso 'api log' sull'utente (403) o di dati (422)
	case "$http_code" in
		*"http status: 201"*) echo "OK: il log e' stato accettato da piGardenWeb." ;;
		*) echo "Il log NON e' stato accettato: leggi il messaggio qui sopra." ; return 1 ;;
	esac

}

#
# Scrive una tipologia di messaggio da inviare via socket server
# $1 tipo messaggio: info, warning, success
# $2 messaggio
#
function message_write {
	local file_message=""
	if [ "$1" = 'info' ]; then
		MESSAGE_INFO="$2"
	elif [ "$1" = "warning" ]; then
		MESSAGE_WARNING="$2"
	elif [ "$1" = "success" ]; then
		MESSAGE_SUCCESS="$2"
	else
		return
	fi
	
}

#
# Imposta lo stgato di una elettrovalvola
# $1 numero dell'elettrovalvola 
# $2 stato da scrivere
#
function ev_set_state {
	write_file "$STATUS_DIR/ev$1" "$2"
}

#
# Scrive un file in un colpo solo: chi lo legge, o un'interruzione di corrente, non lo trova mai a meta'
# $1 file
# $2 contenuto
#
function write_file {
	echo "$2" > "$1.tmp$BASHPID" && $MV -f "$1.tmp$BASHPID" "$1" && return 0
	rm -f "$1.tmp$BASHPID" 2> /dev/null
	return 1
}

#
# Legge lo stato di una elettrovalvola
#
function ev_get_state {
	local state=`cat "$STATUS_DIR/ev$1" 2> /dev/null`
	# Stato illeggibile: si considera aperta, cosi' un close_all la chiude davvero
	[[ "$state" =~ ^[0-2]$ ]] || state=1
	return $state
}

#
# Passando un alias di un'elettrovalvola recupera il numero gpio associato 
# $1 alias elettrovalvola
#
function gpio_alias2number {
	for i in $(seq $EV_TOTAL)
	do
		local g=EV"$i"_GPIO
		local a=EV"$i"_ALIAS
		local gv=${!g}
		local av=${!a}
		if [ "$av" == "$1" ]; then
			return $gv
		fi
	done

	log_write "general" "error" "ERROR solenoid alias not found: $1"
	message_write "warning" "Solenoid alias not found"
	mqtt_status
	exit 1
}

#
# Recupera il numero di una elettrovalvola in base all'alias
# $1 alias dell'elettrovalvola
#
function ev_alias2number {
	for i in $(seq $EV_TOTAL)
	do
		local a=EV"$i"_ALIAS
		local av=${!a}
		if [ "$av" == "$1" ]; then
			return $i
		fi
	done

	log_write "general" "error" "ERROR solenoid alias not found: $1"
	message_write "warning" "Solenoid alias not found"
	mqtt_status
	exit 1
}

#
# Verifica se un alias di una elettrovalvola esiste
# $1 alias dell'elettrovalvola
#
function alias_exists {
	local vret='FALSE'
	for i in $(seq $EV_TOTAL)
	do
		local a=EV"$i"_ALIAS
		local av=${!a}
		if [ "$av" == "$1" ]; then
			vret='TRUE'
		fi
	done

	echo $vret
}

#
# Recupera il numero di gpio associato ad una elettrovalvola
# $1 numero elettrovalvola
#
function ev_number2gpio {
	local i=$1
	local g=EV"$i"_GPIO
	local gv=${!g}
	echo "$gv"
}

#
# Recupera il valore norain associato ad una elettrovalvola
# $1 numero elettrovalvola
#
function ev_number2norain {
	local i=$1
	local g=EV"$i"_NORAIN
	local gv=${!g}
	echo "$gv"
}

#
# Mostra lo stato di tutte le elettrovalvole
#
function ev_status_all {
	for i in $(seq $EV_TOTAL)
	do
		local a=EV"$i"_ALIAS
		local av=${!a}
		ev_get_state $i
		echo -e "$av: $?"
	done
}

#
# Mostra lo stato di una elettrovalvola
# $1 alias elettrovalvola
#
function ev_status {
	ev_alias2number $1
	local i=$?
	ev_get_state $i
	local state=$?
	echo -e "$state"
	return $state
}

#
# Chiude tutte le elettrovalvole
# $1 indica se forzare la chiusura anche per le elettrovalvole con stato di inattività
#
function close_all {

		local failed=0

		for i in $(seq $EV_TOTAL)
		do
			local a=EV"$i"_ALIAS
			local al=${!a}
			ev_status $al
			local state=$?
			#echo "$al = $state"
			if [[ "$state" -gt "0" || "$1" = "force" ]]; then
				ev_close $al || failed=1
				log_write "irrigate" "info" "close_all - Close solenoid '$al'"
			fi
		done

		return $failed

}

#
# Stampa la lista degli alias delle elettrovalvole
#
function list_alias {

		for i in $(seq $EV_TOTAL)
		do
			local a=EV"$i"_ALIAS
			local al=${!a}
			echo $al
		done

}

#
# Stampa un json contanente lo status della centralina
# $1 .. $6 parametri opzionali
# 	- get_cron: aggiunge i dati relativi ai crontab delle scehdulazioni di apertura/chisura
#	- get_cron_open_in: aggiunge i dati relativi ai crontab degli avvii ritardati eseguiti con il comando open_in
#       - get_schedule: aggiunge i dati relativi alle schedulazioni di piGardenSched
#
function json_status {
	local json=""
	local json_last_weather_online="\"\""
	local json_version="\"version\":{\"ver\":$VERSION,\"sub\":$SUB_VERSION,\"rel\":$RELEASE_VERSION}"
	local json_error="\"error\":{\"code\":0,\"description\":\"\"}"
	local last_rain_sensor="";
	local last_rain_online="";
	local last_info=""
	local last_warning=""
	local last_success=""
	local with_get_cron="0"
	local with_get_cron_open_in="0"
	local with_get_schedule="0"
	local current_pid=$!
	local json_event="\"event\": {\"event\": \"$CURRENT_EVENT\", \"alias\": \"$CURRENT_EVENT_ALIAS\"}"

	if [ "$PARENT_PID" -gt "0" ]; then
		current_pid=$PARENT_PID
	fi

	local vret=""
	for i in $1 $2 $3 $4 $5 $6
        do
		if [ $i = "get_cron" ]; then
			with_get_cron="1"
		elif [[ "$i" == get_cron:* ]]; then
			with_get_cron="${i#get_cron:}"
		elif [ $i = "get_cron_open_in" ]; then
			with_get_cron_open_in="1"
		elif [[ "$i" == get_cron_open_in:* ]]; then
			with_get_cron_open_in="${i#get_cron_open_in:}"
		elif [ $i = "get_schedule" ] && [[ $PIGARDENSCHED == "1" ]]; then
			with_get_schedule="1"
		fi
	done

	local json_ev=""
	for i in $(seq $EV_TOTAL)
	do
		local a=EV"$i"_ALIAS
		local av=${!a}
		ev_status $av > /dev/null
		local sv=$?
		if [ -n "$json" ]; then
			json="$json,"
		fi
		json="$json\"$av\":{\"name\":\"$av\",\"state\":$sv}"

		if [ -n "$json_ev" ]; then
			json_ev="$json_ev,"
		fi
		json_ev="$json_ev\"$a\":{\"alias\":\"$av\"}"
	done
	json="\"zones\":{$json},\"ev\":{$json_ev}"

	local last_rain_sensor=`cat "$STATUS_DIR/last_rain_sensor" 2> /dev/null`
	local last_rain_online=`cat "$STATUS_DIR/last_rain_online" 2> /dev/null`

	local last_weather_online=`cat "$STATUS_DIR/last_weather_online" 2> /dev/null`
	# Un file incompleto renderebbe illeggibile l'intera risposta
	if [[ "$last_weather_online" == \{*\} ]]; then
		json_last_weather_online=$last_weather_online
	fi

	last_info="$MESSAGE_INFO"
	last_warning="$MESSAGE_WARNING"
	last_success="$MESSAGE_SUCCESS"
	local json_last_weather_online="\"last_weather_online\":$json_last_weather_online"
	local json_last_rain_sensor="\"last_rain_sensor\":\"$last_rain_sensor\""
	local json_last_rain_online="\"last_rain_online\":\"$last_rain_online\""
	local json_last_info="\"info\":\"$last_info\""	
	local json_last_warning="\"warning\":\"$last_warning\""	
	local json_last_success="\"success\":\"$last_success\""	

	local json_get_cron=""			
	if [ $with_get_cron != "0" ]; then
		local values_open="" 
		local values_close="" 
		local element_for=""
		if [ "$with_get_cron" == "1" ]; then
			element_for="$(seq $EV_TOTAL)"
		else
			ev_alias2number $with_get_cron
			element_for=$?
		fi
		for i in $element_for
		do
			local a=EV"$i"_ALIAS
			local av=${!a}
			local crn="$(cron_get "open" $av)"
			crn=`echo "$crn" | sed ':a;N;$!ba;s/\n/%%/g'`
			values_open="\"$av\": \"$crn\", $values_open"
			local crn="$(cron_get "close" $av)"
			crn=`echo "$crn" | sed ':a;N;$!ba;s/\n/%%/g'`
			values_close="\"$av\": \"$crn\", $values_close"
		done
		if [[ !  -z  $values_open ]]; then
			values_open="${values_open::-2}"
		fi
		if [[ !  -z  $values_close ]]; then
			values_close="${values_close::-2}"
		fi

		json_get_cron="\"open\": {$values_open},\"close\": {$values_close}"
	fi
	local json_cron="\"cron\":{$json_get_cron}"			

	local json_get_schedule=""			
	local json_schedule=""
	if [ $with_get_schedule != "0" ]; then
		json_get_schedule=""
		for scheduled in `$PIGARDENSCHED_PATH sched`
		do
			local ev=$(echo $scheduled|$CUT -f1 -d";")
			local evcomplete="$ev"_ALIAS
			local al=${!evcomplete}
			local json_get_schedule="\"$ev\": {\"alias\": \"$al\", \"entry\": \"$scheduled\"}, $json_get_schedule"
		done
		if [[ !  -z  $json_get_schedule ]]; then
			json_get_schedule="${json_get_schedule::-2}"
		fi
	
		local json_schedule=", \"schedule\":{$json_get_schedule}"
	fi

	local json_get_cron_open_in=""			
	if [ $with_get_cron_open_in != "0" ]; then
		local values_open_in="" 
		local values_open_in_stop="" 
		local element_for=""
		if [ "$with_get_cron_open_in" == "1" ]; then
			element_for="$(seq $EV_TOTAL)"
		else
			ev_alias2number $with_get_cron_open_in
			element_for=$?
		fi
		for i in $element_for
		do
			local a=EV"$i"_ALIAS
			local av=${!a}
			local crn="$(cron_get "open_in" $av)"
			crn=`echo "$crn" | sed ':a;N;$!ba;s/\n/%%/g'`
			values_open_in="\"$av\": \"$crn\", $values_open_in"
			local crn="$(cron_get "open_in_stop" $av)"
			crn=`echo "$crn" | sed ':a;N;$!ba;s/\n/%%/g'`
			values_open_in_stop="\"$av\": \"$crn\", $values_open_in_stop"
		done
		if [[ !  -z  $values_open_in ]]; then
			values_open_in="${values_open_in::-2}"
		fi
		if [[ !  -z  $values_open_in_stop ]]; then
			values_open_in_stop="${values_open_in_stop::-2}"
		fi

		json_get_cron_open_in="\"open_in\": {$values_open_in},\"open_in_stop\": {$values_open_in_stop}"
	fi
	local json_cron_open_in="\"cron_open_in\":{$json_get_cron_open_in}"
	local json_timestamp="\"timestamp\": $(date +%s)"
	local json_sensor="$(json_sensor_status_all)"

	json="{$json_version,$json_timestamp,$json_event,$json,$json_sensor,$json_last_weather_online,$json_error,$json_last_info,$json_last_warning,$json_last_success,$json_last_rain_online,$json_last_rain_sensor,$json_cron,$json_cron_open_in $json_schedule}"

	echo "$json"

	# {"zones":{"1":{"name":"Zona_1","state":1},"2":{"name":"Zona_2","state":0}}}

}

#
# Invia al broker mqtt il json contentente lo stato del sistema
#
# $1 parent pid (opzionale)
#
function mqtt_status {

	if [ ! $MQTT_ENABLE -eq 1 ]; then
		return
	fi

	if [ ! -z "$1" ]; then
		PARENT_PID=$1
	fi

	local js=$(json_status)
	$MOSQUITTO_PUB -h $MQTT_HOST -p $MQTT_PORT -u $MQTT_USER -P $MQTT_PWD -i $MQTT_CLIENT_ID -r -t "$MQTT_TOPIC" -m "$js"
}


#
# Mostra il i parametri dello script
#
function show_usage {
	echo -e "piGarden v. $VERSION.$SUB_VERSION.$RELEASE_VERSION"
	echo -e ""
	echo -e "Usage:"
	echo -e "\t$NAME_SCRIPT init                                         initialize supply and solenoid in closed state"
	echo -e "\t$NAME_SCRIPT open alias [force]                           open a solenoid"
	echo -e "\t$NAME_SCRIPT open_in minute_start minute_stop alias [force]  open a solenoid in minute_start for minute_stop"
	echo -e "\t$NAME_SCRIPT close alias                                  close a solenoid"
	echo -e "\t$NAME_SCRIPT list_alias                                   view list of aliases solenoid"
	echo -e "\t$NAME_SCRIPT ev_status alias                              show status solenoid"
	echo -e "\t$NAME_SCRIPT ev_status_all                                show status solenoids"

	echo -e "\n"
	echo -e "\t$NAME_SCRIPT list_alias_sensor                            view list of aliases sensor"
	echo -e "\t$NAME_SCRIPT sensor_status alias [type]                   show status sensor (type: $SENSOR_STATE_TYPE)"
	echo -e "\t$NAME_SCRIPT sensor_status_set alias type value           set status of sensor (type: $SENSOR_STATE_TYPE)"
	echo -e "\t$NAME_SCRIPT sensor_status_all                            show status of all sensors"

	echo -e "\n"
	echo -e "\t$NAME_SCRIPT last_rain_sensor_timestamp                   show timestamp of last rain sensor"
	echo -e "\t$NAME_SCRIPT last_rain_online_timestamp                   show timestamp of last rain online"
	echo -e "\t$NAME_SCRIPT reset_last_rain_sensor_timestamp             show timestamp of last rain sensor"
	echo -e "\t$NAME_SCRIPT reset_last_rain_online_timestamp             show timestamp of last rain online"
	echo -e "\n"
	echo -e "\t$NAME_SCRIPT json_status [get_cron|get_cron_open_in|get_schedule] show status in json format"
	echo -e "\t$NAME_SCRIPT mqtt_status                                  send status in json format to mqtt broker"
	echo -e "\n"
	echo -e "\t$NAME_SCRIPT check_rain_online                            check rain from online api service"
	echo -e "\t$NAME_SCRIPT check_rain_sensor                            check rain from hardware sensor"
	echo -e "\n"
	echo -e "\t$NAME_SCRIPT log_test                                     send a test log line to piGardenWeb and show the http response"
	echo -e "\n"
	echo -e "\t$NAME_SCRIPT close_all_for_rain                           close all solenoid if it's raining"
	echo -e "\t$NAME_SCRIPT close_all [force]                            close all solenoid"
	echo -e "\n"
	echo -e "\t$NAME_SCRIPT start_socket_server [force]                  start socket server, with 'force' parameter force close socket server if already open"
	echo -e "\t$NAME_SCRIPT stop_socket_server                           stop socket server"
	echo -e "\n"
	echo -e "\t$NAME_SCRIPT reboot                                       reboot system"
	echo -e "\t$NAME_SCRIPT poweroff                                     shutdown system"
	echo -e "\n"
	echo -e "\t$NAME_SCRIPT set_cron_init                                set crontab for initialize control unit"
	echo -e "\t$NAME_SCRIPT del_cron_init                                remove crontab for initialize control unit"
	echo -e "\t$NAME_SCRIPT set_cron_start_socket_server                 set crontab for start socket server"
	echo -e "\t$NAME_SCRIPT del_cron_start_socket_server                 remove crontab for start socket server"
	echo -e "\t$NAME_SCRIPT set_cron_check_rain_sensor                   set crontab for check rein from sensor"
	echo -e "\t$NAME_SCRIPT del_cron_check_rain_sensor                   remove crontab for check rein from sensor"
	echo -e "\t$NAME_SCRIPT set_cron_check_rain_online                   set crontab for check rein from online service"
	echo -e "\t$NAME_SCRIPT del_cron_check_rain_online                   remove crontab for check rein from online service"
	echo -e "\t$NAME_SCRIPT set_cron_close_all_for_rain                  set crontab for close all solenoid when raining"
	echo -e "\t$NAME_SCRIPT del_cron_close_all_for_rain                  remove crontab for close all solenoid when raining"

	echo -e "\t$NAME_SCRIPT add_cron_open alias m h dom mon dow [disbled]	add crontab for open a solenoid"
	echo -e "\t$NAME_SCRIPT del_cron_open alias                          remove all crontab for open a solenoid"
	echo -e "\t$NAME_SCRIPT get_cron_open alias                          get all crontab for open a solenoid"
	echo -e "\t$NAME_SCRIPT del_cron_open_in alias                       remove all crontab for open_in a solenoid"
	echo -e "\t$NAME_SCRIPT add_cron_close alias m h dom mon dow [disabled]	add crontab for close a solenoid"
	echo -e "\t$NAME_SCRIPT del_cron_close alias                         remove all crontab for close a solenoid"
	echo -e "\t$NAME_SCRIPT get_cron_close alias                         get all crontab for close a solenoid"
	echo -e "\n"
	echo -e "\t$NAME_SCRIPT cmd_pigardensched [prm1 [prm2 [prm3]...]]    performs a pigardensched command"
	echo -e "\n"
	echo -e "\t$NAME_SCRIPT debug1 [parameter]|[parameter]|..]           Run debug code 1"
	echo -e "\t$NAME_SCRIPT debug2 [parameter]|[parameter]|..]           Run debug code 2"
}

#
# Mostra un json per una risposta di errore
# $1	codice errore
# $2	messaggio di errore
#
json_error()
{
	echo "{\"error\":{\"code\":$1,\"description\":\"$2\"}}"
}

list_descendants ()
{
  local children=$(ps -o pid= --ppid "$1")

  for pid in $children
  do
    list_descendants "$pid"
  done

  echo "$children"
}

#
# Acquisisce il lock che serializza le operazioni sulle valvole e sul crontab.
# Usa flock: se il processo che lo detiene muore, il sistema lo rilascia da solo.
#
# return: 0 - lock acquisito
#	  1 - lock non disponibile dopo LOCK_TIMEOUT secondi (default 10)
#
function lock {

	[ -e "$LOCK_FILE" ] || : > "$LOCK_FILE"
	# Aperto in sola lettura: basta per flock e funziona anche se il file e' di un altro utente
	exec 9< "$LOCK_FILE"
	if ! flock -w "${LOCK_TIMEOUT:-10}" 9; then
		exec 9<&-
		log_write "general" "error" "Maximum locked time reached"
		return 1
	fi

}

#
# Rilascia il lock
#
function unlock {

	# -u: rilascia anche per i processi in background che hanno ereditato il descrittore
	flock -u 9 2> /dev/null
	exec 9<&-

}

#
# Invia l'identificativo univoco ad uso statistico di utilizzo
#
function send_identifier {

	if [ "$NO_SEND_IDENTIFIER" == "1" ]; then
		return
	fi

	local FILE_ID="/tmp/pigarden.id"

	if [ -f "$FILE_ID" ]; then
		# Se il file non è più vecchio di un giorno esce
		local max_age_file=86400
		local time_file=`$STAT -c %Y "$FILE_ID"`
		local age_file=$((`date +"%s"` - $time_file ))
		#log_write "age_file=$age_file - max_age_file=$max_age_file"
		if [ "$age_file" -lt "$max_age_file" ]; then
			#log_write "Id troppo giovane ($age_file) esce e non esegue l'invio"
			return
		fi
	fi
	local ID=`/sbin/ifconfig | $GREP --color=never -o -E '([[:xdigit:]]{1,2}:){5}[[:xdigit:]]{1,2}' | /usr/bin/head -1 | /usr/bin/md5sum | $CUT -d" " -f 1`
	if [ -z "$ID" ]; then
		return;
	fi
	echo "$ID" > "$FILE_ID"

	log_write "general" "info" "Send installation identifier to collect usage"

	$CURL https://www.lejubila.net/statistic/collect_usage/piGarden/$ID/$VERSION/$SUB_VERSION/$RELEASE_VERSION > /dev/null 2>&1

}

#
# Chiude tutte le elettrovalvole prima di spegnere o riavviare: dopo, nessun cron potrebbe piu' farlo.
# In una subshell: qualunque cosa succeda lo spegnimento deve proseguire
#
function close_all_before_halt {
	(close_all force) &> /dev/null && return 0
	log_write "irrigate" "error" "System is going down but some solenoids are NOT closed"
}

#
# Spenge il sistema 
#
function exec_poweroff {
	trigger_event "exec_poweroff_before" 
	local PATH_SCRIPT=`$READLINK -f "$DIR_SCRIPT/scripts/poweroff.sh"`
        sleep 15
	close_all_before_halt
	. $PATH_SCRIPT
	trigger_event "exec_poweroff_after" 
}

#
# Spenge il sistema 
#
function exec_reboot {
	trigger_event "exec_reboot_before" 
	local PATH_SCRIPT=`$READLINK -f "$DIR_SCRIPT/scripts/reboot.sh"`
        sleep 15
	close_all_before_halt
	. $PATH_SCRIPT
	trigger_event "exec_reboot_after" 
}

#
# Esegue un comando con piGardenSched
#
# $1	parametro 1 
# $2	parametro 2 
# $3	parametro 3 
# $4	parametro 4 
# $5	parametro 5 

function cmd_pigardensched {

	if [ $PIGARDENSCHED == 0 ]; then
		echo "piGardenSched not configured in piGarden" >&2
		log_write "piGardenSched" "error" "piGardenSched not configured in piGarden"
		return 1
	fi

	$PIGARDENSCHED_PATH "$1" "$2" "$3" "$4" "$5"

	if [ $? -ne 0 ]; then
		echo "piGardenSched command failed" >&2
		return 1
	fi
}


#
# Converte da gradi a direzione
#
# $1 gradi
#
function deg2dir {
	local deg=$(echo $1 | $SED 's/\..*$//')
	local dir=""

	if [ "$deg" == "null" ]; then
		echo ""
		return
	fi

	# N	348.75 - 11.25
	if [ $deg -le 11 ]; then
		dir="North"

	# NNE	11.25 - 33.75
	elif [ $deg -le 33 ]; then
		dir="NNE"

	# NE	33.75 - 56.25
	elif [ $deg -le 56 ]; then
		dir="NE"

	# ENE	56.25 - 78.75
	elif [ $deg -le 78 ]; then
		dir="ENE"

	# E	78.75 - 101.25
	elif [ $deg -le 101 ]; then
		dir="East"

	# ESE	101.25 - 123.75
	elif [ $deg -le 123 ]; then
		dir="ESE"

	# SE	123.75 - 146.25
	elif [ $deg -le 146 ]; then
		dir="SE"

	# SSE	146.25 - 168.75
	elif [ $deg -le 168 ]; then
		dir="SSE"

	# S	168.75 - 191.25
	elif [ $deg -le 191 ]; then
		dir="South"

	# SSW	191.25 - 213.75
	elif [ $deg -le 213 ]; then
		dir="SSW"

	# SW	213.75 - 236.25
	elif [ $deg -le 236 ]; then
		dir="SW"

	# WSW	236.25 - 258.75
	elif [ $deg -le 258 ]; then
		dir="WSW"

	# W	258.75 - 281.25
	elif [ $deg -le 281 ]; then
		dir="West"

	# WNW	281.25 - 303.75
	elif [ $deg -le 303 ]; then
		dir="WNW"

	# NW	303.75 - 326.25
	elif [ $deg -le 326 ]; then
		dir="NW"

	# NNW	326.25 - 348.75
	elif [ $deg -le 348 ]; then
		dir="NNW"

	# N	348.75 - 11.25
	else
		dir="North"
	fi

	echo $dir

}

function debug1 {
	. "$DIR_SCRIPT/debug/debug1.sh"	
}

function debug2 {
	. "$DIR_SCRIPT/debug/debug2.sh"	
}

VERSION=0
SUB_VERSION=6
RELEASE_VERSION=5

DIR_SCRIPT=`dirname $0`
NAME_SCRIPT=${0##*/}
# PIGARDEN_CONFIG e PIGARDEN_TMP servono ai test (tests/run.sh) per non toccare l'impianto vero
CONFIG_ETC="${PIGARDEN_CONFIG:-/etc/piGarden.conf}"
TMP_PATH="${PIGARDEN_TMP:-/run/shm}"
if [ ! -d "$TMP_PATH" ]; then
	TMP_PATH="/tmp"
fi
TCPSERVER_PID_FILE="$TMP_PATH/piGardenTcpServer.pid"
TCPSERVER_PID_SCRIPT=$$
RUN_FROM_TCPSERVER=0
TMP_CRON_FILE="$TMP_PATH/pigarden.user.cron.$$"
LOCK_FILE="$TMP_PATH/piGarden.lock"

if [ -f $CONFIG_ETC ]; then
	. $CONFIG_ETC
else
	echo -e "Config file not found in $CONFIG_ETC"
	exit 1
fi

. "$DIR_SCRIPT/include/drv.include.sh"
. "$DIR_SCRIPT/include/cron.include.sh"
. "$DIR_SCRIPT/include/socket.include.sh"
. "$DIR_SCRIPT/include/rain.include.sh"
. "$DIR_SCRIPT/include/sensor.include.sh"
. "$DIR_SCRIPT/include/events.include.sh"

MESSAGE_INFO=""
MESSAGE_WARNING=""
MESSAGE_SUCCESS=""

CURRENT_EVENT=""
CURRENT_EVENT_ALIAS=""

SENSOR_STATE_TYPE="moisture temperature fertility illuminance"

PARENT_PID=0

# Ritardo massimo, in secondi, con cui un avvio ritardato (open_in) puo' ancora partire
OPEN_IN_TOLERANCE=300

if [ -z $SENSOR_TOTAL ]; then
	SENSOR_TOTAL=0
fi

if [ -z $LOG_OUTPUT_DRV_FILE ]; then
	LOG_OUTPUT_DRV_FILE="/dev/null"
fi

if [ -z "$EVENT_DIR" ]; then
	EVENT_DIR="$DIR_SCRIPT/events"
fi

if [ -z $WEATHER_SERVICE ]; then
	WEATHER_SERVICE="drv:wunderground"
elif [ "$WEATHER_SERVICE" != "none" ]; then 
	WEATHER_SERVICE="drv:$WEATHER_SERVICE"
fi

PIGARDENSCHED="0"
if [[ -x "$PIGARDENSCHED_PATH" ]]; then
	PIGARDENSCHED="1"
fi

send_identifier &
setup_drv

#echo "EV_MONOSTABLE=$EV_MONOSTABLE"

case "$1" in
	init) 
		initialize
		;;

	open)
		if [ "empty$2" == "empty" ]; then
			echo -e "Alias solenoid not specified"
			exit 1
		fi
		open_in_on_time "$2" && ev_open "$2" "$3"
		;;

	open_in)
		ev_open_in "$2" "$3" "$4" "$5"
		;;

	close)
		if [ "empty$2" == "empty" ]; then
			echo -e "Alias solenoid not specified"
		fi
		ev_close "$2"
		;;

	list_alias)
		list_alias
		;;

	ev_status)
		ev_status "$2"
		;;

	ev_status_all)
		ev_status_all
		;;

	list_alias_sensor)
		list_alias_sensor
		;;

	sensor_status)
		sensor_status "$2" "$3"
		;;

	sensor_status_all)
		sensor_status_all
		;;

	sensor_status_set)
		sensor_status_set "$2" "$3" "$4"
		;;

	json_sensor_status_all)
		json_sensor_status_all
		;;

	json_status)
		json_status $2 $3 $4 $5 $6
		;;

	mqtt_status)
		mqtt_status "$2"
		;;

	last_rain_sensor_timestamp)
		last_rain_sensor_timestamp
		;;

	last_rain_online_timestamp)
		last_rain_online_timestamp
		;;

	reset_last_rain_sensor_timestamp)
		reset_last_rain_sensor_timestamp
		;;

	reset_last_rain_online_timestamp)
		reset_last_rain_online_timestamp
		;;

	check_rain_online)
		check_rain_online
		;;

	check_rain_sensor)
		check_rain_sensor
		;;

	log_test)
		log_test
		;;

	close_all_for_rain)
		close_all_for_rain
		;;

	close_all)
		close_all "$2"
		;;

        start_socket_server)
                if [ -f "$TCPSERVER_PID_FILE" ]; then
                        echo "Daemon is already running, use \"$0 stop_socket_server\" to stop the service"

			if [ "x$2" == "xforce" ]; then
				sleep 5
				stop_socket_server
			else
                        	exit 1
			fi
                fi

                nohup $0 start_socket_server_daemon > /dev/null 2>&1 &

                echo "Daemon is started widh pid $!"
		log_write "socket_server" "info" "start socket server with pid $!"
                ;;

	start_socket_server_daemon)
		start_socket_server
		;;

	stop_socket_server)
		stop_socket_server
		;;

	socket_server_command)
		socket_server_command
		;;

	set_cron_init)
		set_cron_init
		;;

	del_cron_init)
		del_cron_init
		;;

	set_cron_start_socket_server)
		set_cron_start_socket_server
		;;

	del_cron_start_socket_server)
		del_cron_start_socket_server
		;;

	set_cron_check_rain_sensor)
		set_cron_check_rain_sensor
		;;

	del_cron_check_rain_sensor)
		del_cron_check_rain_sensor
		;;

	set_cron_check_rain_online)
		set_cron_check_rain_online
		;;

	del_cron_check_rain_online)
		del_cron_check_rain_online
		;;

	set_cron_close_all_for_rain)
		set_cron_close_all_for_rain
		;;

	del_cron_close_all_for_rain)
		del_cron_close_all_for_rain
		;;

	add_cron_open)
		add_cron_open "$2" "$3" "$4" "$5" "$6" "$7" "$8"
		;;

	del_cron_open)
		del_cron_open "$2"
		;;

	del_cron_open_in)
		del_cron_open_in "$2"
		;;

	get_cron_open)
		get_cron_open "$2"
		;;

	add_cron_close)
		add_cron_close "$2" "$3" "$4" "$5" "$6" "$7" "$8"
		;;

	del_cron_close)
		del_cron_close "$2"
		;;

	get_cron_close)
		get_cron_close "$2"
		;;

	cmd_pigardensched)
		cmd_pigardensched "$2" "$3" "$4" "$5"
		;;

	reboot)
		exec_reboot
		;;

	poweroff)
		exec_poweroff
		;;

	debug1)
		debug1 "$2" "$3" "$4" "$5"
		;;

	debug2)
		debug2 "$2" "$3" "$4" "$5"
		;;


	*) 
		show_usage
		exit 1
		;;
esac
# Esito del comando eseguito: va conservato, altrimenti lo script uscirebbe con
# l'esito delle rm qui sotto (1 quando i file temporanei non esistono)
RC=$?

# Elimina eventuali file temporani utilizzati per la gestione dei cron e i messaggi per il sockt server
rm -f "$TMP_CRON_FILE" "$TMP_CRON_FILE-2" 2> /dev/null

exit $RC
