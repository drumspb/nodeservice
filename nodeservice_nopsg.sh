#!/bin/bash
#
# nodeservice    Service Manager for cluster with VIP
#
# chkconfig: 2345 90 10
# description: Service Manager for cluster VIP

# Защита от двойного запуска
LOCKFILE="/var/run/nodeservice.lock"
if [ -f "$LOCKFILE" ]; then
    pid=$(cat "$LOCKFILE")
    if kill -0 $pid 2>/dev/null; then
        echo "nodeservice already running (PID: $pid)"
        exit 1
    else
        rm -f "$LOCKFILE"
    fi
fi
echo $$ > "$LOCKFILE"
trap "rm -f $LOCKFILE" EXIT

# Основные настройки кластера
NODE_CLUSTER="192.168.202.101"  # VIP кластера
CLUSTER_INTERFACE="eth0"        # Интерфейс для VIP

# IP-адреса узлов
NODE1_IP="192.168.202.99"       # s1vm1
NODE2_IP="192.168.202.100"      # s1vm2

# IP-адреса для проверки связи
NODE1_CHECK_IP="192.168.202.99"   # Проверочный IP для s1vm1
NODE2_CHECK_IP="192.168.202.100"  # Проверочный IP для s2vm2

# Файл состояния (reservation)
RESERV_FILE="/opt/seaproject/isa/data/config/reserv"

# Настройки SMB
SMB_SERVICE="smb"                      # Имя службы SMB
SMB_INIT_SCRIPT="/etc/init.d/$SMB_SERVICE"

# Настройки SSH
SSH_USER="root"                       # Пользователь SSH
SSH_TIMEOUT=300

# Настройки rsync для cron
RSYNC_SOURCE="/drbd-data/"

# Логирование
NODE_LOG="/var/log/nodeservice.log"
MONITOR_PID="/var/run/nodeservice-monitor.pid"
LOG_SIZE_LIMIT=10485760               # 10MB лимит логов

desc="Service Manager with VIP"

# Настройки isamodule
ISAMODULE_CONF="/opt/seaproject/isa/scripts/autostart/isamodule.conf"
ISAMODULE_SCRIPT="isamodule"
ISAMODULE_SERVICE="/etc/init.d/$ISAMODULE_SCRIPT"

# Модули для PRIMARY режима (с полным функционалом)
PRIMARY_MODULES="DataGate DiagnosticsUnit IsaCore DataDisplayUnit SITOPUnit UniUdpLink TallyingDaemon2 ControlUnitMonitoring LogExternalDataCollector"

# Модули для STANDBY режима (без UniUdpLink и TallyingDaemon2)
STANDBY_MODULES="DataGate DiagnosticsUnit IsaCore DataDisplayUnit SITOPUnit ControlUnitMonitoring LogExternalDataCollector"

# Функция для ротации логов
rotate_logs() {
    if [ -f "$NODE_LOG" ] && [ "$(stat -c%s "$NODE_LOG" 2>/dev/null || echo 0)" -gt $LOG_SIZE_LIMIT ]; then
        local timestamp
        timestamp=$(date '+%Y%m%d_%H%M%S')
        mv "$NODE_LOG" "${NODE_LOG}.${timestamp}"
        touch "$NODE_LOG"
        chmod 644 "$NODE_LOG"
        echo "$(date '+%Y-%m-%d %H:%M:%S'): Rotated log file" >> "$NODE_LOG"
    fi
}

# Определяем текущий узел
determine_node() {
    local hostname
    hostname=$(hostname -s 2>/dev/null || echo "")
    case "$hostname" in
        s1vm1) echo "NODE1" ;;
        s1vm2) echo "NODE2" ;;
        *)
            # Определяем по IP
            local node_ip
            node_ip=$(ip addr show $CLUSTER_INTERFACE 2>/dev/null | awk '/inet / {print $2}' | cut -d/ -f1)
            for ip in $node_ip; do
                if [ "$ip" = "$NODE1_IP" ]; then
                    echo "NODE1"
                    return 0
                elif [ "$ip" = "$NODE2_IP" ]; then
                    echo "NODE2"
                    return 0
                fi
            done
            echo "UNKNOWN"
            ;;
    esac
}

CURRENT_NODE=$(determine_node)
case "$CURRENT_NODE" in
    "NODE1")
        PEER_NODE_IP="$NODE2_IP"
        PEER_CHECK_IP="$NODE2_CHECK_IP"
        OUR_NODE_IP="$NODE1_IP"
        OUR_CHECK_IP="$NODE1_CHECK_IP"
        ;;
    "NODE2")
        PEER_NODE_IP="$NODE1_IP"
        PEER_CHECK_IP="$NODE1_CHECK_IP"
        OUR_NODE_IP="$NODE2_IP"
        OUR_CHECK_IP="$NODE2_CHECK_IP"
        ;;
    *)
        PEER_NODE_IP=""
        PEER_CHECK_IP=""
        OUR_NODE_IP=""
        echo "ERROR: Cannot determine node identity!" >&2
        exit 1
        ;;
esac

_ILOG_LAST_MESSAGE=""
_ILOG_REPEAT_COUNT=0

ilog() {
    local current_message="$1"
    local timestamp
    timestamp=$(date '+%Y-%m-%d %H:%M:%S')

    # Ротация логов если нужно
    rotate_logs

    if [ "$current_message" = "$_ILOG_LAST_MESSAGE" ]; then
        ((_ILOG_REPEAT_COUNT++))
    else
        # Выводим информацию о предыдущих повторениях
        if [ $_ILOG_REPEAT_COUNT -gt 1 ]; then
            echo "$timestamp [$CURRENT_NODE]: [REPEATED $_ILOG_REPEAT_COUNT times]" >> $NODE_LOG
        fi

        # Выводим новое сообщение
        echo "$timestamp [$CURRENT_NODE]: $current_message" >> $NODE_LOG

        # Сбрасываем счетчики
        _ILOG_LAST_MESSAGE="$current_message"
        _ILOG_REPEAT_COUNT=0
    fi
}

# Утилиты для вывода
print_success() {
    echo -n "[ OK ]"
}

print_failure() {
    echo -n "[ FAILED ]"
}

# Проверка статуса isamodule
check_isamodule_status() {
    if [ ! -x "$ISAMODULE_SERVICE" ]; then
        echo "not_installed"
        return 1
    fi
    
    # Проверяем запущены ли специфические модули
    if $ISAMODULE_SERVICE status | grep -q "UniUdpLink.*running"; then
        echo "primary_mode"
        return 0
    else
        echo "standby_mode"
        return 0
    fi
}

# Управление isamodule в PRIMARY режиме
configure_isamodule_primary() {
    ilog "Configuring isamodule for PRIMARY mode"
    
    # Обновляем конфиг с полным набором модулей
    echo "modules=($PRIMARY_MODULES)" > "$ISAMODULE_CONF"
    ilog "Updated isamodule.conf with PRIMARY modules"
    
    # Запускаем специфические модули если они не запущены
    if ! $ISAMODULE_SERVICE status | grep -q "UniUdpLink.*running"; then
        ilog "Starting UniUdpLink module"
        $ISAMODULE_SERVICE UniUdpLink start > /dev/null 2>&1
    fi
    
    if ! $ISAMODULE_SERVICE status | grep -q "TallyingDaemon2.*running"; then
        ilog "Starting TallyingDaemon2 module"
        $ISAMODULE_SERVICE TallyingDaemon2 start > /dev/null 2>&1
    fi
    
    ilog "isamodule PRIMARY configuration completed"
}

# Управление isamodule в STANDBY режиме
configure_isamodule_standby() {
    ilog "Configuring isamodule for STANDBY mode"
    
    # Останавливаем специфические модули если они запущены
    if $ISAMODULE_SERVICE status | grep -q "UniUdpLink.*running"; then
        ilog "Stopping UniUdpLink module"
        $ISAMODULE_SERVICE UniUdpLink stop > /dev/null 2>&1
    fi
    
    if $ISAMODULE_SERVICE status | grep -q "TallyingDaemon2.*running"; then
        ilog "Stopping TallyingDaemon2 module"
        $ISAMODULE_SERVICE TallyingDaemon2 stop > /dev/null 2>&1
    fi
    
    # Обновляем конфиг с урезанным набором модулей
    echo "modules=($STANDBY_MODULES)" > "$ISAMODULE_CONF"
    ilog "Updated isamodule.conf with STANDBY modules"
    
    ilog "isamodule STANDBY configuration completed"
}


# Управление службой SMB
manage_smb_service() {
    local action="$1"

    if [ ! -x "$SMB_INIT_SCRIPT" ]; then
        ilog "ERROR: SMB init script not found: $SMB_INIT_SCRIPT"
        return 1
    fi

    case "$action" in
        start)
            ilog "Starting SMB service"
            $SMB_INIT_SCRIPT start > /dev/null 2>&1
            local result=$?
            if [ $result -eq 0 ]; then
                ilog "SMB service started successfully"
            else
                ilog "SMB service start failed with code: $result"
            fi
            return $result
            ;;
        stop)
            ilog "Stopping SMB service"
            $SMB_INIT_SCRIPT stop > /dev/null 2>&1
            local result=$?
            if [ $result -eq 0 ]; then
                ilog "SMB service stopped successfully"
            else
                ilog "SMB service stop failed with code: $result"
            fi
            return $result
            ;;
        *)
            ilog "ERROR: Unknown action for SMB service: $action"
            return 1
            ;;
    esac
}

# Управление rsync cron задачей
add_rsync_cron_job() {
    # Проверяем есть ли уже такая задача
    if crontab -l 2>/dev/null | grep -q "rsync.*${RSYNC_SOURCE}.*${PEER_NODE_IP}"; then
        ilog "Rsync задача уже существует в cron для ${PEER_NODE_IP}"
        return 0
    fi
    
    ilog "Добавляю rsync в cron для синхронизации с ${PEER_NODE_IP}"
    local cron_job="*/5 * * * * rsync -avz --delete ${RSYNC_SOURCE} root@${PEER_NODE_IP}:${RSYNC_SOURCE}"
    
    (crontab -l 2>/dev/null; echo "${cron_job}") | crontab -
    nohup rsync -avz --delete "${RSYNC_SOURCE}" "root@${PEER_NODE_IP}:${RSYNC_SOURCE}" &
}

remove_rsync_cron_job() {
    # Проверяем есть ли такая задача в cron
    if crontab -l 2>/dev/null | grep -q "rsync.*${RSYNC_SOURCE}.*${PEER_NODE_IP}"; then
        ilog "Удаляю rsync задачу из cron для ${PEER_NODE_IP}"
        (crontab -l 2>/dev/null | grep -v "rsync.*${RSYNC_SOURCE}.*${PEER_NODE_IP}") | crontab -
    fi
    # Если задачи нет - ничего не делаем и не логируем
}

# Проверка доступности пира
check_peer_alive() {
    if [ -z "$PEER_CHECK_IP" ]; then
        return 1
    fi

    # Проверяем ping (2 попытки, timeout 2 секунды)
    if ping -c 2 -W 2 $PEER_CHECK_IP > /dev/null 2>&1; then
        return 0
    fi

    return 1
}

# Получение статуса пира через SSH
get_peer_status() {
    local peer_status
    local ssh_exit_code

    # Получаем статус и код возврата SSH
    peer_status=$(ssh -o ConnectTimeout=$SSH_TIMEOUT -o BatchMode=yes -o StrictHostKeyChecking=no \
        $SSH_USER@$PEER_CHECK_IP "cat $RESERV_FILE 2>/dev/null || echo '0'" 2>/dev/null)
    ssh_exit_code=$?

    if [ $ssh_exit_code -eq 0 ] && [ -n "$peer_status" ]; then
        echo "$peer_status"
    else
        echo "0"
    fi
}

# Получение времени изменения файла пира
get_peer_file_time() {
    local peer_time=$(ssh -o ConnectTimeout=$SSH_TIMEOUT -o BatchMode=yes -o StrictHostKeyChecking=no \
        $SSH_USER@$PEER_CHECK_IP "stat -c %Y $RESERV_FILE 2>/dev/null || echo '0'" 2>/dev/null)

    if [ $? -eq 0 ] && [ -n "$peer_time" ]; then
        echo "$peer_time"
    else
        echo "0"
    fi
}

# Получение нашего времени изменения файла
get_our_file_time() {
    if [ -f "$RESERV_FILE" ]; then
        stat -c %Y "$RESERV_FILE" 2>/dev/null || echo "0"
    else
        echo "0"
    fi
}

# Проверка наличия VIP
check_vip() {
    ip addr show $CLUSTER_INTERFACE 2>/dev/null | grep -q "inet $NODE_CLUSTER/"
    return $?
}

# Управление VIP
manage_vip() {
    local action="$1"

    if [ "$action" = "add" ]; then
        if ! check_vip; then
            ilog "Adding VIP $NODE_CLUSTER to $CLUSTER_INTERFACE"
            ip addr add $NODE_CLUSTER/24 dev $CLUSTER_INTERFACE label ${CLUSTER_INTERFACE}:cluster 2>/dev/null
            if [ $? -eq 0 ]; then
                ilog "VIP added successfully"
                # Добавляем rsync в cron после успешного добавления VIP
            else
                ilog "ERROR: Failed to add VIP"
            fi
        fi
        add_rsync_cron_job
    elif [ "$action" = "remove" ]; then
        if check_vip; then
            ilog "Removing VIP $NODE_CLUSTER from $CLUSTER_INTERFACE"
            # Удаляем rsync из cron перед снятием VIP
            ip addr del $NODE_CLUSTER/24 dev $CLUSTER_INTERFACE 2>/dev/null
            if [ $? -eq 0 ]; then
                ilog "VIP removed successfully"
            else
                ilog "ERROR: Failed to remove VIP"
            fi
        fi
        remove_rsync_cron_job
    fi
}

# Проверка статуса SMB
check_smb_status() {
    if netstat -tlnp 2>/dev/null | grep -q ":139\|:445"; then
        echo "running"
        return 0
    fi

    if ps aux | grep -v grep | grep -q "smbd\|nmbd"; then
        echo "running"
        return 0
    fi

    echo "stopped"
    return 1
}

# Арбитраж по времени файла при конфликте
resolve_conflict() {
    local our_time=$(get_our_file_time)
    local peer_time=$(get_peer_file_time)

    ilog "Арбитраж: наше время=$our_time, время пира=$peer_time"

    # Безопасный арбитраж - если не можем получить время пира
    if [ "$peer_time" = "0" ]; then
        ilog "Не удалось получить время пира - проверяем состояние VIP"
        if check_vip; then
            ilog "VIP настроен у нас - оставляем VIP"
            return 0
        else
            ilog "VIP не настроен у нас - снимаем VIP"
            return 1
        fi
    fi

    # Нормальный арбитраж по времени
    if [ "$our_time" -gt "$peer_time" ]; then
        ilog "Мы выиграли арбитраж (новее файл) - оставляем VIP"
        return 0
    else
        ilog "Пир выиграл арбитраж (новее файл) - снимаем VIP"
        return 1
    fi
}

# Переключение в режим primary (запуск SMB + isamodule)
promote_to_primary() {
    ilog "=== STARTING PROMOTION TO PRIMARY ==="

    # 1. Запускаем SMB службу
    ilog "Starting SMB service..."
    manage_smb_service start
    
    # 2. Настраиваем isamodule для PRIMARY режима
    ilog "Configuring isamodule for PRIMARY mode..."
    configure_isamodule_primary

    ilog "=== PROMOTION SUCCESSFUL ==="
    return 0
}

# Переключение в режим standby (остановка SMB + настройка isamodule)
demote_to_standby() {
    ilog "=== STARTING DEMOTION TO STANDBY ==="

    # 1. Останавливаем SMB службу
    ilog "Stopping SMB service..."
    manage_smb_service stop
    
    # 2. Настраиваем isamodule для STANDBY режима
    ilog "Configuring isamodule for STANDBY mode..."
    configure_isamodule_standby

    ilog "=== DEMOTION SUCCESSFUL ==="
    return 0
}

# Основная логика с арбитражем
evaluate_cluster_status() {
    local our_status=$(cat $RESERV_FILE 2>/dev/null || echo "0")
    local peer_status="0"
    local peer_alive=0

    # Проверяем доступность пира
    if check_peer_alive; then
        peer_alive=1
        peer_status=$(get_peer_status)
        ilog "Peer alive, status: $peer_status"
    else
        ilog "Peer NOT alive, our_status: $our_status"
    fi

    # Логика с арбитражем
    if [ "$peer_alive" -eq 0 ]; then
        # Пир недоступен
        if [ "$our_status" = "1" ]; then
            # Мы активны и пир недоступен
            ilog "Peer dead and we are active - keeping VIP"
            promote_to_primary
            manage_vip add
        else
            # Мы неактивны и пир недоступен
            ilog "Peer dead and we are inactive - checking VIP reachability"
            if check_vip; then
                # У нас есть VIP но статус 0 - исправляем
                ilog "We have VIP but status is 0 - correcting"
                echo "1" > $RESERV_FILE
                promote_to_primary
            else
                # Все правильно - нет VIP
                ilog "No VIP - all good"
                manage_vip remove
                demote_to_standby
            fi
        fi
    else
        # Пир доступен
        if [ "$our_status" = "1" ] && [ "$peer_status" = "1" ]; then
            # КОНФЛИКТ: оба активны
            ilog "CONFLICT: both nodes active - using file time arbitration"
            if resolve_conflict; then
                # Мы победили - оставляем VIP
                ilog "We won arbitration - keeping VIP"
                promote_to_primary
                manage_vip add
            else
                # Мы проиграли - снимаем VIP
                ilog "Peer won arbitration - removing VIP"
                manage_vip remove
                echo "0" > $RESERV_FILE
                demote_to_standby
            fi

        elif [ "$our_status" = "1" ] && [ "$peer_status" = "0" ]; then
            # Мы активны, пир неактивен
            ilog "We are active, peer inactive - normal state"
            promote_to_primary
            manage_vip add

        elif [ "$our_status" = "0" ] && [ "$peer_status" = "1" ]; then
            # Мы неактивны, пир активен
            ilog "We are inactive, peer active - normal state"
            demote_to_standby
            manage_vip remove
        fi
    fi
}

# Монитор кластера
monitor_daemon() {
    ilog "=== CLUSTER MONITOR STARTED ==="
    ilog "Node: $CURRENT_NODE ($OUR_NODE_IP)"
    ilog "Peer: $PEER_NODE_IP"
    ilog "VIP: $NODE_CLUSTER"

    # Инициализация файла состояния
    if [ ! -f "$RESERV_FILE" ]; then
        echo "0" > $RESERV_FILE
        chmod 666 $RESERV_FILE 2>/dev/null
        ilog "Created reservation file: $RESERV_FILE"
    fi

    # Основной цикл мониторинга
    local last_status="$(cat $RESERV_FILE 2>/dev/null || echo "0")"

    while true; do
        rotate_logs

        current_status=$(cat $RESERV_FILE 2>/dev/null || echo "0")
        if [ "$current_status" != "$last_status" ]; then
            ilog "Status changed: $last_status -> $current_status"
            last_status="$current_status"
        fi

        evaluate_cluster_status

        # Спим перед следующей проверкой
        sleep 5
    done
}

# Запуск монитора
start_monitor() {
    # Проверяем, не запущен ли уже
    if [ -f "$MONITOR_PID" ]; then
        local pid=$(cat "$MONITOR_PID" 2>/dev/null)
        if kill -0 $pid 2>/dev/null; then
            echo "Monitor already running with PID: $pid"
            return 0
        else
            echo "Removing stale PID file"
            rm -f "$MONITOR_PID"
        fi
    fi

    # Запускаем монитор в фоне
    monitor_daemon &
    local pid=$!
    echo $pid > "$MONITOR_PID"
    echo "Monitor started with PID: $pid"

    # Даем время на инициализацию
    sleep 2

    return 0
}

# Остановка монитора
stop_monitor() {
    local result=0

    if [ -f "$MONITOR_PID" ]; then
        local pid=$(cat "$MONITOR_PID")
        if kill -0 $pid 2>/dev/null; then
            echo "Stopping monitor (PID: $pid)"
            kill $pid
            sleep 1
            if kill -0 $pid 2>/dev/null; then
                echo "Monitor did not stop, forcing..."
                kill -9 $pid
            fi
        else
            echo "Monitor process not found (PID: $pid)"
        fi
        rm -f "$MONITOR_PID"
    else
        echo "Monitor PID file not found: $MONITOR_PID"
    fi

    return $result
}

# Основные команды
start() {
    echo -n "Starting $desc: "
    if start_monitor; then
        print_success
        echo
        return 0
    else
        print_failure
        echo
        return 1
    fi
}

stop() {
    echo -n "Stopping $desc: "
    if stop_monitor; then
        print_success
        echo
        return 0
    else
        print_failure
        echo
        return 1
    fi
}

restart() {
    stop
    sleep 2
    start
}

status() {
    echo "=== Cluster Status ==="
    echo "Script: $0"
    echo "Node: $CURRENT_NODE ($OUR_NODE_IP)"
    echo "Peer: $PEER_NODE_IP"
    echo "VIP: $NODE_CLUSTER on $CLUSTER_INTERFACE"
    echo

    # Статус монитора
    if [ -f "$MONITOR_PID" ]; then
        local pid=$(cat "$MONITOR_PID")
        if kill -0 $pid 2>/dev/null; then
            echo "Monitor: RUNNING (PID: $pid)"
        else
            echo "Monitor: STALE PID file"
        fi
    else
        echo "Monitor: STOPPED"
    fi

    # Статус VIP
    if check_vip; then
        echo "VIP: CONFIGURED"
    else
        echo "VIP: NOT CONFIGURED"
    fi

    # Статус SMB
    local smb_status=$(check_smb_status)
    echo "SMB: $smb_status"

    # Статус isamodule
    local isa_status=$(check_isamodule_status)
    echo "isamodule: $isa_status"
    if [ -f "$ISAMODULE_CONF" ]; then
        echo "  Config: $(cat $ISAMODULE_CONF 2>/dev/null)"
    fi

    # Статус reservation
    local reserv=$(cat $RESERV_FILE 2>/dev/null || echo "0")
    local our_time=$(get_our_file_time)
    echo "Reservation: $reserv (modified: $(date -d @$our_time 2>/dev/null || echo $our_time))"

    # Статус пира
    if check_peer_alive; then
        peer_status=$(get_peer_status)
        peer_time=$(get_peer_file_time)
        echo "Peer: ALIVE (status: $peer_status, modified: $(date -d @$peer_time 2>/dev/null || echo $peer_time))"
    else
        echo "Peer: NOT ALIVE"
    fi

    echo
    echo "=== Recent Logs ($NODE_LOG) ==="
    if [ -f "$NODE_LOG" ]; then
        tail -20 "$NODE_LOG"
    else
        echo "Log file not found"
    fi
}

# Команды ручного управления
force_primary() {
    echo "Forcing primary mode (VIP + SMB)..."
    echo "1" > $RESERV_FILE
    promote_to_primary
    manage_vip add
    echo "Primary mode activated"
    return 0
}

force_standby() {
    echo "Forcing standby mode (no VIP + no SMB)..."
    echo "0" > $RESERV_FILE
    demote_to_standby
    manage_vip remove
    echo "Standby mode activated"
    return 0
}

enable() {
    chkconfig nodeservice on
    echo "Service nodeservice enabled to start at boot"
}

disable() {
    chkconfig nodeservice off
    echo "Service nodeservice disabled from starting at boot"
}

case "$1" in
    start)
        start
        ;;
    stop)
        stop
        ;;
    restart)
        restart
        ;;
    status)
        status
        ;;
    primary)
        force_primary
        ;;
    standby)
        force_standby
        ;;
    enable)
        enable
        ;;
    disable)
        disable
        ;;
    *)
        echo "Usage: $0 {start|stop|restart|status|primary|standby|enable|disable}"
        echo
        echo "Commands:"
        echo "  start       - Start cluster monitor"
        echo "  stop        - Stop cluster monitor"
        echo "  restart     - Restart cluster monitor"
        echo "  status      - Show cluster status"
        echo "  primary     - Force primary mode"
        echo "  standby     - Force standby mode"
        echo "  enable      - Enable service at boot"
        echo "  disable     - Disable service at boot"
        exit 1
        ;;
esac