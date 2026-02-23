#!/bin/bash
#
# nodeservice    Service Manager for cluster with PostgreSQL replication
#
# chkconfig: 2345 90 10
# description: Service Manager for cluster VIP with PostgreSQL replication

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

# Настройки PostgreSQL 9.2
PG_DATA_DIR="/drbd-postgresql/pgsql/9.2/main"  # Путь к данным PostgreSQL
PG_RECOVERY_FILE="$PG_DATA_DIR/recovery.conf"  # Файл репликации
PG_VERSION="9.2"                       # Версия PostgreSQL
PG_SERVICE="postgresql"                # Имя службы в /etc/init.d/
PG_LOG_DIR="/var/log/postgresql"

# Пути к бинарникам PostgreSQL
PG_CTL="/usr/pgsql-9.2/bin/pg_ctl"
INIT_SCRIPT="/etc/init.d/$PG_SERVICE"

# Настройки SMB
SMB_SERVICE="smb"                      # Имя службы SMB
SMB_INIT_SCRIPT="/etc/init.d/$SMB_SERVICE"

# Настройка NMB

# Настройки SSH
SSH_USER="root"                       # Пользователь SSH
SSH_TIMEOUT=300

# Настройки rsync для cron
RSYNC_SOURCE="/drbd-data/"

# Логирование
NODE_LOG="/var/log/nodeservice.log"
MONITOR_PID="/var/run/nodeservice-monitor.pid"
LOG_SIZE_LIMIT=10485760               # 10MB лимит логов

desc="Service Manager with PostgreSQL 9.2 Replication"

# Настройки isamodule
ISAMODULE_CONF="/opt/seaproject/isa/scripts/autostart/isamodule.conf"
ISAMODULE_SCRIPT="isamodule"
ISAMODULE_SERVICE="/etc/init.d/$ISAMODULE_SCRIPT"

# Модули для PRIMARY режима (с полным функционалом)
PRIMARY_MODULES="DataGate DiagnosticsUnit IsaCore DataDisplayUnit SITOPUnit UniUdpLink TallyingDaemon2 ControlUnitMonitoring LogExternalDataCollector"

# Модули для STANDBY режима (без UniUdpLink и TallyingDaemon2)
STANDBY_MODULES="DataGate DiagnosticsUnit IsaCore DataDisplayUnit SITOPUnit ControlUnitMonitoring LogExternalDataCollector"

# Настройки авто-восстановления реплики
REPLICA_HEAL_ENABLED="yes"                    # Включить авто-восстановление
REPLICA_HEAL_LOG="/var/log/pg_replica_heal.log"
REPLICA_HEAL_PID="/var/run/pg_replica_heal.pid"
REPLICA_CHECK_INTERVAL=30                      # Интервал проверки логов (секунд)
REPLICA_HEAL_LOCK="/var/run/pg_replica_heal.lock"
PG_LOG_PATTERN="postgresql-*.log"
REPLICA_LAST_CHECK="/tmp/pg_replica_last_check"

REPLICA_ERROR_PATTERNS=(
    "record .* length at"
    "invalid record length at"
    "could not restore file from archive"
    "cp: cannot stat.*wal_archive"
    "requested WAL segment .* has already been removed"
    "WAL segment .* could not be found"
    "could not connect to the primary server"
    "connection refused"
    "replication terminated by primary server"
)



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

# Функция для логирования в оба места
heal_log() {
    local message="$1"
    local timestamp=$(date '+%Y-%m-%d %H:%M:%S')
    
    # В общий лог через ilog
    ilog "$message"
    
    # В специальный лог восстановления
    echo "$timestamp [$CURRENT_NODE] $message" >> "$REPLICA_HEAL_LOG"
}

# Утилиты для вывода
print_success() {
    echo -n "[ OK ]"
}

print_failure() {
    echo -n "[ FAILED ]"
}

# Проверка статуса PostgreSQL 9.2
check_postgresql_status() {
    # Проверка через psql (самая надежная!)
    if su - postgres -c "psql -c 'SELECT 1' 2>/dev/null" >/dev/null 2>&1; then
        echo "running"
        return 0
    fi
    
    # Проверка через ps
    if ps aux | grep -v grep | grep -q "postmaster.*${PG_DATA_DIR}"; then
        # Процесс есть, проверяем не в startup ли он
        if ps aux | grep -v grep | grep -q "postgres: startup process"; then
            echo "startup"
            return 2
        else
            echo "starting"
            return 3
        fi
    fi

    # Проверка через ss
    if command -v ss >/dev/null 2>&1; then
        if ss -tlnp 2>/dev/null | grep -q ":5432.*LISTEN"; then
            echo "running"
            return 0
        fi
    fi

    echo "stopped"
    return 1
}

# Проверка режима репликации PostgreSQL 9.2
check_postgresql_replication_mode() {
    if [ ! -d "$PG_DATA_DIR" ]; then
        echo "no_data_dir"
        return 1
    fi

    # Проверяем наличие данных
    if [ ! -f "${PG_DATA_DIR}/PG_VERSION" ]; then
        echo "no_data"  # Данных нет
        return 2
    fi

    # Для PostgreSQL 9.2 проверяем recovery.conf
    if [ -f "$PG_RECOVERY_FILE" ]; then
        if grep -q "standby_mode = 'on'" "$PG_RECOVERY_FILE" 2>/dev/null; then
            echo "standby"
        else
            echo "primary"
        fi
    else
        echo "primary"
    fi
}

# Проверка наличия ошибок в логах PostgreSQL
check_pg_log_for_errors() {
    
    local log_file inode size offset last_inode last_offset

    log_file=$(ls -t "$PG_LOG_DIR"/$PG_LOG_PATTERN 2>/dev/null | head -1)
    [ -z "$log_file" ] && return 0

    inode=$(stat -c %i "$log_file")
    size=$(stat -c %s "$log_file")

    if [ -f "$REPLICA_LAST_CHECK" ]; then
        read last_inode last_offset < "$REPLICA_LAST_CHECK" 2>/dev/null || {
            last_inode=""
            last_offset=0
        }
    else
        last_inode=""
        last_offset=0
    fi

    # Определяем offset для чтения
    if [ "$inode" != "$last_inode" ] || [ "$size" -lt "$last_offset" ]; then
        offset=0
        ilog "Новый лог-файл или ротация, начинаем с начала"
    else
        offset=$last_offset
    fi

    # Если файл не изменился - выходим
    if [ "$size" -eq "$offset" ]; then
        return 0
    fi

    # Собираем regex
    local pattern_re
    pattern_re=$(printf "%s|" "${REPLICA_ERROR_PATTERNS[@]}")
    pattern_re="${pattern_re%|}"

    # Читаем новые строки
    local new_data
    new_data=$(tail -c +"$((offset + 1))" "$log_file" 2>/dev/null)
    
    # ========== ДЕБАГ ==========
    ilog "========== ДЕБАГ ЧТЕНИЯ ЛОГА =========="
    ilog "Читаю байты $((offset+1))-$size (всего $((size-offset)) байт)"
    ilog "Количество новых строк: $(echo "$new_data" | wc -l)"
    ilog "Первые 3 строки новых данных:"
    echo "$new_data" | head -3 | while read line; do
        ilog "  [НОВОЕ] $line"
    done
    # ============================
    
    # Проверяем наличие ошибок
    local errors
    errors=$(echo "$new_data" | grep -iE "$pattern_re" | tail -5)
    
    # ========== ДЕБАГ 2 ==========
    if [ -n "$errors" ]; then
        ilog "========== НАЙДЕНЫ СОВПАДЕНИЯ =========="
        ilog "Паттерны поиска: $pattern_re"
        ilog "Найденные строки:"
        echo "$errors" | while read line; do
            ilog "  [НАЙДЕНО] $line"
        done
        ilog "========================================"
    else
        ilog "✅ Совпадений с паттернами не найдено"
        # Покажем примеры строк, которые НЕ совпали
        ilog "Примеры строк без совпадений:"
        echo "$new_data" | head -5 | while read line; do
            ilog "  [OK] $line"
        done
    fi
    # ==============================
    
    # ВСЕГДА сохраняем новую позицию!
    echo "$inode $size" > "$REPLICA_LAST_CHECK"
    
    if [ -n "$errors" ]; then
        ilog "❌ WAL/REPLICA ERROR detected in PostgreSQL log"
        ilog "Последние совпадения:"
        echo "$errors" | while read line; do
            ilog "  $line"
        done
        return 1
    fi
    
    return 0
}

# # Проверка наличия ошибок в логах PostgreSQL (ГИБРИД)
# check_pg_log_for_errors() {
#     local pg_log_dir="${PG_LOG_DIR:-/var/log/postgresql}"
#     local last_check_file="$REPLICA_LAST_CHECK"
#     local found=0
    
#     # Время последней проверки
#     local last_time=0
#     if [ -f "$last_check_file" ]; then
#         last_time=$(cat "$last_check_file" 2>/dev/null || echo "0")
#     fi
#     local current_time=$(date +%s)
    
#     ilog "Проверка логов с $(date -d @$last_time '+%Y-%m-%d %H:%M:%S')"
    
#     for logfile in "$pg_log_dir"/postgresql-*.log; do
#         [ -f "$logfile" ] || continue
        
#         # 1. Сначала быстрая проверка по времени модификации файла
#         local file_mod=$(stat -c %Y "$logfile" 2>/dev/null || echo 0)
#         if [ $file_mod -le $last_time ]; then
#             continue  # файл не менялся с прошлой проверки
#         fi
        
#         ilog "   Проверяю файл: $(basename $logfile)"
        
#         # 2. Ищем строки, добавленные после last_time (используем tac + awk)
#         # tac читает файл с конца - быстрее для больших логов
#         tac "$logfile" | awk -v last="$last_time" -v patterns="$(printf "%s\n" "${REPLICA_ERROR_PATTERNS[@]}")" '
#         BEGIN {
#             split(patterns, pat_array, "\n")
#         }
#         {
#             # Парсим дату из начала строки
#             if (match($0, /^([0-9]{4}-[0-9]{2}-[0-9]{2}) ([0-9]{2}:[0-9]{2}:[0-9]{2})/, arr)) {
#                 log_time = arr[1] " " arr[2]
#                 # Конвертируем в timestamp
#                 cmd = "date -d \"" log_time "\" +%s 2>/dev/null"
#                 cmd | getline log_epoch
#                 close(cmd)
                
#                 # Если строка старше last_time - прекращаем чтение (т.к. идем с конца)
#                 if (log_epoch <= last) {
#                     exit
#                 }
                
#                 # Проверяем паттерны
#                 for (i in pat_array) {
#                     if ($0 ~ pat_array[i]) {
#                         print $0
#                         exit
#                     }
#                 }
#             }
#         }' | while read line; do
#             ilog "🚨 НАЙДЕНА ОШИБКА: в строке: $line"
#             found=1
#             break
#         done
        
#         [ $found -eq 1 ] && break
#     done
    
#     # Сохраняем время последней проверки
#     echo "$current_time" > "$last_check_file"
    
#     if [ $found -eq 1 ]; then
#         ilog "✅ Найдены ошибки - требуется восстановление"
#         return 0
#     else
#         ilog "✅ Ошибок не найдено"
#         return 1
#     fi
# }

# Проверка отставания реплики
check_replication_lag() {
    if [ "$(check_postgresql_replication_mode)" != "standby" ]; then
        return 1  # Не реплика
    fi
    
    if [ "$(check_postgresql_status)" != "running" ]; then
        return 1  # PostgreSQL не запущен
    fi
    
    # Проверяем отставание через SQL (если PostgreSQL отвечает)
    local lag=$(sudo -u postgres psql -t -c "SELECT GREATEST(0, EXTRACT(EPOCH FROM (now() - pg_last_xact_replay_timestamp())))::bigint;" 2>/dev/null | tr -d ' ')
    
    if [ -n "$lag" ] && [ "$lag" -gt 300 ]; then  # Отставание больше 5 минут
        ilog "Реплика отстает на $lag секунд"
        return 0
    fi
    
    return 1
}

# Полное восстановление реплики через pg_basebackup для PostgreSQL 9.2
# Полное восстановление реплики через pg_basebackup для PostgreSQL 9.2
recover_replica_full() {
    local primary_host="192.168.202.101"  # VIP мастера
    local result=1
    local timeout=300  # таймаут на basebackup в секундах
    
    touch "$REPLICA_HEAL_LOG" 2>/dev/null
    chmod 644 "$REPLICA_HEAL_LOG" 2>/dev/null
    
    heal_log "=== НАЧАЛО ПОЛНОГО ВОССТАНОВЛЕНИЯ РЕПЛИКИ (PostgreSQL 9.2) ==="
    
    # 1. ПРОВЕРКА СТАТУСА УЗЛА
    local reserv_status=$(cat $RESERV_FILE 2>/dev/null || echo "0")
    if [ "$reserv_status" = "1" ]; then
        heal_log "ОШИБКА: Этот узел активен (primary), восстановление на primary запрещено"
        return 1
    fi
    
    # 2. ПРОВЕРКА ДОСТУПНОСТИ МАСТЕРА
    if ! ping -c 2 -W 2 "$primary_host" >/dev/null 2>&1; then
        heal_log "ОШИБКА: Мастер $primary_host недоступен"
        return 1
    fi
    
    # 3. LOCK (защита от параллельных запусков)
    if [ -f "$REPLICA_HEAL_LOCK" ]; then
        local lock_pid=$(cat "$REPLICA_HEAL_LOCK" 2>/dev/null)
        if kill -0 "$lock_pid" 2>/dev/null; then
            heal_log "Восстановление уже выполняется (PID: $lock_pid)"
            return 1
        else
            heal_log "Удаляю старый lock-файл (процесс $lock_pid не существует)"
            rm -f "$REPLICA_HEAL_LOCK"
        fi
    fi
    echo $$ > "$REPLICA_HEAL_LOCK"
    
    # 4. ПОДГОТОВКА .PGPASS
    if ! su - postgres -c "test -f ~/.pgpass" 2>/dev/null; then
        heal_log "Создаю .pgpass для пользователя postgres"
        su - postgres -c "echo '$primary_host:5432:*:replication:replication_password' > ~/.pgpass"
        su - postgres -c "chmod 600 ~/.pgpass"
    fi
    
    # 5. ОСТАНОВКА POSTGRESQL
    heal_log "Останавливаю PostgreSQL и убиваю все процессы..."
    if [ -x "$INIT_SCRIPT" ]; then
        $INIT_SCRIPT stop > /dev/null 2>&1
    fi
    sleep 3
    pkill -9 -f "postmaster.*${PG_DATA_DIR}" 2>/dev/null
    pkill -9 -f "postgres:.*" 2>/dev/null
    sleep 2
    
    # 6. УДАЛЕНИЕ СТАРОЙ ДИРЕКТОРИИ
    heal_log "Удаляю старую директорию данных"
    rm -rf "$PG_DATA_DIR"
    
    # 7. СОЗДАНИЕ НОВОЙ
    heal_log "Создаю чистую директорию"
    mkdir -p "$PG_DATA_DIR"
    chown postgres:postgres "$PG_DATA_DIR"
    chmod 0700 "$PG_DATA_DIR"
    
    # 8. BASEBACKUP С ТАЙМАУТОМ
    heal_log "Запускаю pg_basebackup с мастера $primary_host (таймаут ${timeout} сек)..."
    heal_log "Команда: pg_basebackup -h $primary_host -U replication -D $PG_DATA_DIR -P -v -x"
    
    # Используем timeout для защиты от зависания
    sudo -u postgres pg_basebackup -h "$primary_host" -U replication -D "$PG_DATA_DIR" -P -v -x 2>&1 | while read line; do
        if [[ "$line" != *"could not change directory"* ]]; then
            heal_log "basebackup: $line"
        fi
    done
    
    local backup_result=${PIPESTATUS[0]}  # pg_basebackup
    
    if [ $backup_result -eq 0 ]; then
        heal_log "✅ pg_basebackup успешно завершен"
        
        # 9. RECOVERY.CONF
        heal_log "Создаю recovery.conf для PostgreSQL 9.2"
        cat > "$PG_DATA_DIR/recovery.conf" << EOF
standby_mode = 'on'
primary_conninfo = 'host=$primary_host port=5432 user=replication password=replication_password'
trigger_file = '/tmp/promote_standby'
EOF
        
        chown postgres:postgres "$PG_DATA_DIR/recovery.conf"
        chmod 600 "$PG_DATA_DIR/recovery.conf"
        chmod 0700 "$PG_DATA_DIR"
        chown -R postgres:postgres "$PG_DATA_DIR"
        
        # 10. ЗАПУСК POSTGRESQL
        heal_log "Запускаю PostgreSQL..."
        if [ -x "$INIT_SCRIPT" ]; then
            $INIT_SCRIPT start > /dev/null 2>&1
        else
            sudo -u postgres $PG_CTL -D "$PG_DATA_DIR" start > /dev/null 2>&1
        fi
        
        # 11. ОЖИДАНИЕ ЗАПУСКА
        heal_log "Ожидаю запуска PostgreSQL (до 60 секунд)..."
        local wait_count=0
        while [ $wait_count -lt 30 ]; do
            sleep 2
            ((wait_count+=2))
            
            if su - postgres -c "psql -c 'SELECT 1' 2>/dev/null" >/dev/null 2>&1; then
                heal_log "✅ PostgreSQL успешно запущен и отвечает на запросы (через ${wait_count} сек)"
                result=0
                break
            fi
        done
    else
        if [ $backup_result -eq 124 ]; then
            heal_log "❌ ОШИБКА: pg_basebackup превысил таймаут ${timeout} секунд"
        else
            heal_log "❌ ОШИБКА: pg_basebackup не удался (код: $backup_result)"
        fi
    fi
    
    # 12. ОБРАБОТКА РЕЗУЛЬТАТА
    if [ $result -eq 0 ]; then
        heal_log "=== ВОССТАНОВЛЕНИЕ УСПЕШНО ЗАВЕРШЕНО ==="
        
        # Сохраняем позицию в логе
        local current_log=$(ls -t "$PG_LOG_DIR"/$PG_LOG_PATTERN 2>/dev/null | head -1)
        if [ -n "$current_log" ]; then
            local new_inode=$(stat -c %i "$current_log")
            local new_size=$(stat -c %s "$current_log")
            echo "$new_inode $new_size" > "$REPLICA_LAST_CHECK"
            heal_log "✅ Сохранена позиция в логе: inode=$new_inode, offset=$new_size"
        fi
        
        # Задержка перед выходом
        heal_log "⏳ Жду 10 секунд перед завершением..."
        sleep 10
    else
        heal_log "=== ОШИБКА: Восстановление не удалось ==="
    fi
    
    # 13. ОЧИСТКА LOCK-ФАЙЛА
    rm -f "$REPLICA_HEAL_LOCK"
    return $result
}

# Демон авто-восстановления
replica_heal_daemon() {
    ilog "=== ЗАПУСК ДЕМОНА АВТО-ВОССТАНОВЛЕНИЯ РЕПЛИКИ ==="
    
    while true; do
        local pg_mode=$(check_postgresql_replication_mode)
        
        # Если данных нет - сразу восстановление
        if [ "$pg_mode" = "no_data" ] || [ "$pg_mode" = "no_data_dir" ]; then
            ilog "Данные PostgreSQL отсутствуют - запускаю восстановление"
            recover_replica_full
            continue
        fi
        
        if [ "$pg_mode" = "standby" ]; then
            local pg_status=$(check_postgresql_status)
            
            if [ "$pg_status" = "stopped" ]; then
                ilog "PostgreSQL остановлен - запускаю восстановление"
                recover_replica_full
                continue
            fi
            
            # В startup - даем время на запуск!
            if [ "$pg_status" = "startup" ] || [ "$pg_status" = "starting" ]; then
                ilog "PostgreSQL в состоянии $pg_status - ожидаю запуска"
                # Проверяем ошибки в логе
                ilog ">>> ВЫЗОВ check_pg_log_for_errors (startup/starting)"
                if ! check_pg_log_for_errors; then
                    ilog "Обнаружены ошибки WAL - запускаю восстановление"
                    recover_replica_full
                    continue
                fi
                sleep 10
                continue
            fi
            
            if [ "$pg_status" = "running" ]; then
                if ! su - postgres -c "psql -c 'SELECT 1' 2>/dev/null" >/dev/null 2>&1; then
                    ilog "PostgreSQL не отвечает - проверяю логи"
                    ilog ">>> ВЫЗОВ check_pg_log_for_errors (psql failed)"
                    if ! check_pg_log_for_errors; then
                        ilog "Обнаружены ошибки - запускаю восстановление"
                        recover_replica_full
                        continue
                    fi
                fi
            fi
            
            # Основная проверка логов
            ilog ">>> ВЫЗОВ check_pg_log_for_errors (плановая проверка)"
            if ! check_pg_log_for_errors; then
                ilog "Обнаружены ошибки WAL - запускаю восстановление"
                recover_replica_full
                continue
            fi
            
            if [ "$pg_status" = "running" ] && check_replication_lag; then
                ilog "Большое отставание реплики - запускаю восстановление"
                recover_replica_full
                continue
            fi
        fi
        
        sleep "$REPLICA_CHECK_INTERVAL"
    done
}

start_replica_heal() {
    if [ "$REPLICA_HEAL_ENABLED" != "yes" ]; then
        ilog "Авто-восстановление реплики отключено в настройках"
        return 0
    fi
    
    # Создаем лог-файл если его нет
    touch "$REPLICA_HEAL_LOG" 2>/dev/null
    chmod 644 "$REPLICA_HEAL_LOG" 2>/dev/null
    
    if [ -f "$REPLICA_HEAL_PID" ]; then
        local pid=$(cat "$REPLICA_HEAL_PID" 2>/dev/null)
        if kill -0 $pid 2>/dev/null; then
            ilog "Демон авто-восстановления уже запущен с PID: $pid"
            return 0
        else
            rm -f "$REPLICA_HEAL_PID"
        fi
    fi
    
    replica_heal_daemon &
    local pid=$!
    echo $pid > "$REPLICA_HEAL_PID"
    ilog "Демон авто-восстановления запущен с PID: $pid"
    
    return 0
}

# Остановка демона авто-восстановления
stop_replica_heal() {
    if [ -f "$REPLICA_HEAL_PID" ]; then
        local pid=$(cat "$REPLICA_HEAL_PID")
        if kill -0 $pid 2>/dev/null; then
            ilog "Останавливаю демон авто-восстановления (PID: $pid)"
            kill $pid
            sleep 1
            if kill -0 $pid 2>/dev/null; then
                ilog "Демон не остановился, принудительно..."
                kill -9 $pid
            fi
        fi
        rm -f "$REPLICA_HEAL_PID"
    fi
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

# Переключение PostgreSQL 9.2 в режим primary и запуск SMB + isamodule
promote_to_primary() {
    ilog "=== STARTING PROMOTION TO PRIMARY ==="

    local current_status=$(check_postgresql_status)
    local current_mode=$(check_postgresql_replication_mode)

    ilog "Current PostgreSQL: status=$current_status, mode=$current_mode"

    if [ "$current_mode" = "primary" ]; then
        ilog "PostgreSQL is already in primary mode"
    else
        # 1. Останавливаем PostgreSQL если запущен
        if [ "$current_status" = "running" ]; then
            ilog "Stopping PostgreSQL..."

            # Пробуем через init скрипт
            if [ -x "$INIT_SCRIPT" ]; then
                $INIT_SCRIPT stop > /dev/null 2>&1
                local stop_result=$?
                if [ $stop_result -ne 0 ]; then
                    ilog "WARNING: Init script stop failed, trying pg_ctl..."
                    if [ -x "$PG_CTL" ]; then
                        sudo -u postgres $PG_CTL -D "$PG_DATA_DIR" -m fast stop > /dev/null 2>&1
                    fi
                fi
            elif [ -x "$PG_CTL" ]; then
                sudo -u postgres $PG_CTL -D "$PG_DATA_DIR" -m fast stop > /dev/null 2>&1
            else
                # Посылаем SIGTERM процессу
                local pid=$(head -1 "$PG_DATA_DIR/postmaster.pid" 2>/dev/null)
                if [ -n "$pid" ]; then
                    kill -TERM $pid
                fi
            fi

            # Ждем остановки (до 15 секунд)
            local wait_count=0
            while [ $wait_count -lt 15 ]; do
                if [ "$(check_postgresql_status)" = "stopped" ]; then
                    ilog "PostgreSQL stopped successfully"
                    break
                fi
                sleep 1
                ((wait_count++))
            done

            if [ $wait_count -eq 15 ]; then
                ilog "WARNING: PostgreSQL did not stop gracefully, forcing..."
                pkill -9 -f "postgres.*$PG_DATA_DIR" 2>/dev/null || true
                sleep 2
            fi
        fi

        # 2. Удаляем или переименовываем recovery.conf
        if [ -f "$PG_RECOVERY_FILE" ]; then
            ilog "Renaming recovery.conf to recovery.done"
            mv "$PG_RECOVERY_FILE" "${PG_DATA_DIR}/recovery.done" 2>/dev/null || \
            rm -f "$PG_RECOVERY_FILE"
        fi

        # 3. Удаляем trigger файл если есть
        local trigger_file="/tmp/postgresql.trigger"
        if [ -f "$trigger_file" ]; then
            rm -f "$trigger_file"
        fi

        # 4. Запускаем PostgreSQL как primary
        ilog "Starting PostgreSQL as primary..."

        local start_result=1
        if [ -x "$INIT_SCRIPT" ]; then
            $INIT_SCRIPT start > /dev/null 2>&1
            start_result=$?
        elif [ -x "$PG_CTL" ]; then
            sudo -u postgres $PG_CTL -D "$PG_DATA_DIR" start > /dev/null 2>&1
            start_result=$?
        else
            ilog "ERROR: No method to start PostgreSQL found!"
            return 1
        fi

        # Даем время на запуск
        sleep 3
    fi

    # 5. Запускаем SMB службу
    ilog "Starting SMB service..."
    manage_smb_service start
    
    # 6. Настраиваем isamodule для PRIMARY режима
    ilog "Configuring isamodule for PRIMARY mode..."
    configure_isamodule_primary

    # 7. Проверяем результат
    local new_status=$(check_postgresql_status)
    local new_mode=$(check_postgresql_replication_mode)

    ilog "Promotion result: status=$new_status, mode=$new_mode"

    if [ "$new_status" = "running" ] && [ "$new_mode" = "primary" ]; then
        ilog "=== PROMOTION SUCCESSFUL ==="
        return 0
    else
        ilog "=== PROMOTION FAILED ==="
        return 1
    fi
}

# Переключение PostgreSQL 9.2 в режим standby и остановка SMB + настройка isamodule
demote_to_standby() {
    ilog "=== STARTING DEMOTION TO STANDBY ==="

    # 1. Останавливаем SMB службу
    ilog "Stopping SMB service..."
    manage_smb_service stop
    
    # 2. Настраиваем isamodule для STANDBY режима
    ilog "Configuring isamodule for STANDBY mode..."
    configure_isamodule_standby

    local current_status=$(check_postgresql_status)
    local current_mode=$(check_postgresql_replication_mode)

    ilog "Current PostgreSQL: status=$current_status, mode=$current_mode"

    if [ "$current_mode" = "standby" ]; then
        ilog "PostgreSQL is already in standby mode"
        return 0
    fi

    # 3. Останавливаем PostgreSQL если запущен
    if [ "$current_status" = "running" ]; then
        ilog "Stopping PostgreSQL..."

        if [ -x "$INIT_SCRIPT" ]; then
            $INIT_SCRIPT stop > /dev/null 2>&1
            local stop_result=$?
            if [ $stop_result -ne 0 ]; then
                ilog "WARNING: Init script stop failed, trying pg_ctl..."
                if [ -x "$PG_CTL" ]; then
                    sudo -u postgres $PG_CTL -D "$PG_DATA_DIR" -m fast stop > /dev/null 2>&1
                fi
            fi
        elif [ -x "$PG_CTL" ]; then
            sudo -u postgres $PG_CTL -D "$PG_DATA_DIR" -m fast stop > /dev/null 2>&1
        else
            local pid=$(head -1 "$PG_DATA_DIR/postmaster.pid" 2>/dev/null)
            if [ -n "$pid" ]; then
                kill -TERM $pid
            fi
        fi

        # Ждем остановки
        local wait_count=0
        while [ $wait_count -lt 15 ]; do
            if [ "$(check_postgresql_status)" = "stopped" ]; then
                ilog "PostgreSQL stopped successfully"
                break
            fi
            sleep 1
            ((wait_count++))
        done

        if [ $wait_count -eq 15 ]; then
            ilog "WARNING: PostgreSQL did not stop gracefully, forcing..."
            pkill -9 -f "postgres.*$PG_DATA_DIR" 2>/dev/null || true
            sleep 2
        fi
    fi

    # 4. Делаем полный basebackup с текущего primary
    ilog "🔄 Запускаю полное восстановление с primary..."
    recover_replica_full
    local recovery_result=$?

    if [ $recovery_result -ne 0 ]; then
        ilog "❌ recover_replica_full не удался!"
        return 1
    fi

    # 5. Проверяем результат
    local new_status=$(check_postgresql_status)
    local new_mode=$(check_postgresql_replication_mode)

    ilog "Demotion result: status=$new_status, mode=$new_mode"

    if [ "$new_status" = "running" ] && [ "$new_mode" = "standby" ]; then
        ilog "=== DEMOTION SUCCESSFUL ==="
        return 0
    else
        ilog "=== DEMOTION FAILED ==="
        return 1
    fi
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

    # Отладка
    # echo "DEBUG: ssh_exit_code=$ssh_exit_code, peer_status='$peer_status'" >> /tmp/debug.log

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

    # Проверяем текущий режим PostgreSQL
    local pg_mode=$(check_postgresql_replication_mode)
    local pg_status=$(check_postgresql_status)
    ilog "PostgreSQL: status=$pg_status, mode=$pg_mode"

    # Логика с арбитражем
    if [ "$peer_alive" -eq 0 ]; then
        # Пир недоступен
        if [ "$our_status" = "1" ]; then
            # Мы активны и пир недоступен
            ilog "Peer dead and we are active - keeping VIP"
            if [ "$pg_mode" != "primary" ]; then
                promote_to_primary
            fi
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
                if [ "$pg_mode" != "standby" ]; then
                    demote_to_standby
                fi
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
                if [ "$pg_mode" != "primary" ]; then
                    promote_to_primary
                fi
                manage_vip add
            else
                # Мы проиграли - снимаем VIP
                ilog "Peer won arbitration - removing VIP"
                manage_vip remove
                echo "0" > $RESERV_FILE
                if [ "$pg_mode" != "standby" ]; then
                    demote_to_standby
                fi
            fi

        elif [ "$our_status" = "1" ] && [ "$peer_status" = "0" ]; then
            # Мы активны, пир неактивен
            ilog "We are active, peer inactive - normal state"
            if [ "$pg_mode" != "primary" ]; then
                promote_to_primary
            fi
            manage_vip add

        elif [ "$our_status" = "0" ] && [ "$peer_status" = "1" ]; then
            # Мы неактивны, пир активен
            ilog "We are inactive, peer active - normal state"
            if [ "$pg_mode" != "standby" ]; then
                demote_to_standby
            fi
            manage_vip remove

        # else
        #     # Оба неактивны - выбираем primary по IP
        #     ilog "Both inactive - electing primary by IP"
        #     local our_ip_num=$(echo $OUR_NODE_IP | awk -F. '{print $4}')
        #     local peer_ip_num=$(echo $PEER_NODE_IP | awk -F. '{print $4}')

        #     if [ $peer_ip_num -gt $our_ip_num]; then
        #         ilog "We become primary (our IP $OUR_NODE_IP < peer IP $PEER_NODE_IP)"
        #         echo "1" > $RESERV_FILE
        #         promote_to_primary
        #         manage_vip add
        #     else
        #         ilog "Peer becomes primary (our IP $OUR_NODE_IP >= peer IP $PEER_NODE_IP)"
        #         manage_vip remove
        #         demote_to_standby
        #     fi
        fi
    fi

    # # Синхронизация флага активности с файлом состояния
    # if check_vip; then
    #     if [ "$our_status" = "0" ]; then
    #         ilog "VIP is configured but status is 0 - updating to 1"
    #         echo "1" > $RESERV_FILE
    #     fi
    # else
    #     if [ "$our_status" = "1" ]; then
    #         ilog "VIP is not configured but status is 1 - updating to 0"
    #         echo "0" > $RESERV_FILE
    #     fi
    # fi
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

    # Запускаем демон авто-восстановления
    start_replica_heal

    # Даем время на инициализацию
    sleep 2

    return 0
}

# Остановка монитора
stop_monitor() {
    local result=0

    # Останавливаем демон авто-восстановления
    stop_replica_heal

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
    echo "=== PostgreSQL 9.2 Cluster Status ==="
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

    # Статус PostgreSQL
    local pg_status=$(check_postgresql_status)
    local pg_mode=$(check_postgresql_replication_mode)
    echo "PostgreSQL: $pg_status ($pg_mode)"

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
    echo "Forcing primary mode (VIP + PostgreSQL primary + SMB)..."
    echo "1" > $RESERV_FILE
    promote_to_primary
    manage_vip add
    echo "Primary mode activated"
    return 0
}

force_standby() {
    echo "Forcing standby mode (no VIP + PostgreSQL standby + no SMB)..."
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
    heal-status)
        echo "=== Replica Auto-Heal Status ==="
        if [ -f "$REPLICA_HEAL_PID" ]; then
            local pid=$(cat "$REPLICA_HEAL_PID")
            if kill -0 $pid 2>/dev/null; then
                echo "Auto-heal daemon: RUNNING (PID: $pid)"
            else
                echo "Auto-heal daemon: STALE PID"
            fi
        else
            echo "Auto-heal daemon: STOPPED"
        fi
        echo "Enabled: $REPLICA_HEAL_ENABLED"
        echo "Check interval: $REPLICA_CHECK_INTERVAL seconds"
        echo
        echo "=== Recent Heal Logs ==="
        if [ -f "$REPLICA_HEAL_LOG" ]; then
            tail -10 "$REPLICA_HEAL_LOG"
        else
            echo "No heal log yet"
        fi
        ;;
    heal-force)
        echo "Forcing full replica recovery..."
        recover_replica_full
        ;;
    *)
        echo "Usage: $0 {start|stop|restart|status|primary|standby|heal-status|heal-force}"
        echo
        echo "Commands:"
        echo "  start       - Start cluster monitor"
        echo "  stop        - Stop cluster monitor"
        echo "  restart     - Restart cluster monitor"
        echo "  status      - Show cluster status"
        echo "  primary     - Force primary mode"
        echo "  standby     - Force standby mode"
        echo "  heal-status - Show auto-heal daemon status"
        echo "  heal-force  - Force full replica recovery"
        exit 1
        ;;
esac