#!/system/bin/sh
# uid_guard 名单注入器
#
# 名单唯一来源：ksud module config --internal uid_guard（键 uids，逗号分隔）。
# 由 WebUI 维护，也可以手动改：
#   su -c '/data/adb/ksu/bin/ksud module config --internal uid_guard set uids "a.b,c.d"'
#
# 为什么不用配置文件：/data/adb/modules/<id>/ 的内容被 SELinux 标成
# system_file，WebUI 的命令跑在 u:r:ksu:s0 域，写不进模块目录，所以名单
# 只能落在 KernelSU 自己的配置接口里。
#
# 注入时机：
#   1. 开机（KernelSU service 阶段）注入一次；
#   2. 第一次注入/卸载周期结束 60 秒后再执行一次，兜住开机阶段
#      PackageManager / ksud 尚未就绪、或 packages.list 写入较晚的情况；
#   3. WebUI 每次勾选/取消勾选后立即重跑，并在 60 秒后再兜底一次；
#      连续改动会重置计时，只保留最后一次改动之后的兜底。
#   4. 取消勾选全部应用时，注入哨兵 uid=99999 覆盖掉内核里的旧名单
#      （内核侧 uid_guard_set() 不接受空数组），实现“关闭过滤”。
#
# 名单为空 / 解析失败时保持功能关闭（fail-open），不会退化成“全量隐藏”。
#
# 注入器只在需要时短暂加载：名单写进内核后立即 rmmod，避免在
# /proc/modules、/sys/module 里留下常驻模块痕迹（名单本身不随卸载丢失）。

case "$0" in
	*/*) MODDIR=${0%/*} ;;
	*) MODDIR=$(dirname "$0") ;;
esac

LOG="$MODDIR/last_boot.log"
KO="$MODDIR/ko/uid_guard_cfg.ko"
PLIST="${UG_PACKAGES_LIST:-/data/system/packages.list}"
MODID=uid_guard
MARKER="$MODDIR/.injected"
RUN_LOCK="$MODDIR/.run.lock"
RETRY_PID_FILE="$MODDIR/.retry.pid"
SCRIPT="$MODDIR/service.sh"
SH="${UG_SH:-/system/bin/sh}"
[ -x "$SH" ] || SH=sh
RETRY_DELAY="${UG_RETRY_DELAY:-60}"

export PATH="/system/bin:/system/xbin:/data/adb/ksu/bin:$PATH"

log() {
	printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >> "$LOG"
}

# ---------------------------------------------------------------- 运行身份
# 无参数 = 开机由 KernelSU 调起；WebUI 传 webui；兜底子进程传 retry。
RUN_REASON="${1:-auto}"
case "$RUN_REASON" in
	boot|webui|retry|manual) ;;
	*) RUN_REASON=manual ;;
esac
if [ "$RUN_REASON" = "auto" ]; then
	# 开机后 2 分钟内仍按 boot 处理：KernelSU 的 service 阶段通常远早于
	# sys.boot_completed=1；手动在开机后立刻执行也能正确重写日志。
	bootish=0
	if [ -r /proc/uptime ]; then
		up=$(cut -d. -f1 /proc/uptime 2>/dev/null)
		case "$up" in
			''|*[!0-9]*) ;;
			*) if [ "$up" -lt 120 ]; then bootish=1; fi ;;
		esac
	fi
	if [ "$bootish" = "1" ]; then
		RUN_REASON=boot
	elif [ -x /system/bin/getprop ] &&
	     [ "$(/system/bin/getprop sys.boot_completed 2>/dev/null)" = "1" ]; then
		RUN_REASON=manual
	else
		RUN_REASON=boot
	fi
fi

# 开机那一次重写日志；其余运行追加，超过 128 KiB 轮转一次。
if [ "$RUN_REASON" = "boot" ]; then
	: > "$LOG"
	rm -f "$MARKER" "$RETRY_PID_FILE" 2>/dev/null
else
	if [ -f "$LOG" ]; then
		size=$(wc -c < "$LOG" 2>/dev/null | tr -d ' \r\n')
		case "$size" in ''|*[!0-9]*) size=0 ;; esac
		if [ "$size" -gt 131072 ]; then
			mv -f "$LOG" "$LOG.old" 2>/dev/null
			: > "$LOG"
		fi
	fi
fi

# ---------------------------------------------------------------- 并发锁
cleanup_lock() {
	rm -rf "$RUN_LOCK" 2>/dev/null
}

acquire_lock() {
	i=0
	while [ "$i" -lt 20 ]; do
		if mkdir "$RUN_LOCK" 2>/dev/null; then
			echo "$$" > "$RUN_LOCK/pid" 2>/dev/null
			trap cleanup_lock EXIT INT TERM HUP
			return 0
		fi
		if [ -d "$RUN_LOCK" ]; then
			now=$(date +%s 2>/dev/null || echo 0)
			mtime=$(stat -c %Y "$RUN_LOCK" 2>/dev/null || echo "$now")
			case "$mtime" in ''|*[!0-9]*) mtime=$now ;; esac
			if [ "$now" -gt 0 ] && [ $((now - mtime)) -gt 300 ]; then
				rm -rf "$RUN_LOCK" 2>/dev/null
				continue
			fi
		fi
		sleep 1
		i=$((i + 1))
	done
	return 1
}

# ---------------------------------------------------------------- 兜底重跑
stop_old_retry() {
	[ -f "$RETRY_PID_FILE" ] || return 0
	old=$(cat "$RETRY_PID_FILE" 2>/dev/null | tr -d ' \r\n')
	rm -f "$RETRY_PID_FILE" 2>/dev/null
	case "$old" in ''|*[!0-9]*) return 0 ;; esac
	kill -0 "$old" 2>/dev/null || return 0
	cmd=$(tr '\0' ' ' < "/proc/$old/cmdline" 2>/dev/null)
	case "$cmd" in
		*service.sh*retry*|*retry*service.sh*) kill "$old" 2>/dev/null ;;
	esac
}

schedule_retry() {
	stop_old_retry
	# 子进程自己写 pid（真正会 sleep 的进程）。优先 nohup，避免父 shell
	# 退出时的 SIGHUP 把兜底进程带走；没有 nohup 时用外部 sh -c 后台进程。
	if command -v nohup >/dev/null 2>&1; then
		nohup "$SH" -c 'echo "$$" > "$4"; trap "" HUP; sleep "$1"; exec "$3" "$2" retry' \
			sh "$RETRY_DELAY" "$SCRIPT" "$SH" "$RETRY_PID_FILE" \
			0</dev/null >/dev/null 2>&1 &
	else
		# 用外部 sh -c 而不是 subshell：$$ 必须是这个后台进程自己的 PID，
		# 才能被下一次 schedule_retry 杀掉重置计时。
		"$SH" -c 'echo "$$" > "$4"; trap "" HUP; sleep "$1"; exec "$3" "$2" retry' \
			sh "$RETRY_DELAY" "$SCRIPT" "$SH" "$RETRY_PID_FILE" \
			0</dev/null >/dev/null 2>&1 &
	fi
	log "retry scheduled after ${RETRY_DELAY}s"
}

# ---------------------------------------------------------------- 注入
# inject_list <uids> <clear?>
#   clear=0：正常注入并记录 marker
#   clear=1：注入哨兵 99999，覆盖内核旧名单
inject_list() {
	uids="$1"
	clear_mode="$2"
	RESULT=failed

	if command -v lsmod >/dev/null 2>&1 &&
	   lsmod 2>/dev/null | grep -q '^uid_guard_cfg'; then
		rmmod uid_guard_cfg 2>/dev/null
	fi

	if "$KSUD" insmod "$KO" uids="$uids" 2>>"$LOG"; then
		log "injected via ksud: $KSUD"
		if command -v rmmod >/dev/null 2>&1 &&
		   rmmod uid_guard_cfg 2>/dev/null; then
			log "injected, injector unloaded"
		else
			log "injected, rmmod failed (injector stays loaded)"
		fi

		if [ "$clear_mode" = "1" ]; then
			rm -f "$MARKER" 2>/dev/null
			RESULT=cleared
			log "cleared previous uids (sentinel 99999)"
		else
			echo "$uids" > "$MARKER" 2>/dev/null
			RESULT=injected
		fi
	else
		log "ksud insmod failed (init returned error)"
	fi
}

# ---------------------------------------------------------------- 主流程
if ! acquire_lock; then
	log "run=$RUN_REASON busy: another inject is running, skip"
	# 锁被占时也排一次兜底，避免这次配置改动没人接手。
	if [ "$RUN_REASON" != "retry" ]; then
		schedule_retry
	fi
	exit 0
fi

log "run=$RUN_REASON pid=$$ retry_delay=${RETRY_DELAY}s"

[ -f "$KO" ] || KO="$MODDIR/uid_guard_cfg.ko"
if [ ! -f "$KO" ]; then
	log "MISS ko: $KO"
	exit 0
fi

KSUD=""
for cand in /data/adb/ksu/bin/ksud /data/adb/ksud; do
	if [ -x "$cand" ]; then
		KSUD="$cand"
		break
	fi
done
if [ -z "$KSUD" ] && command -v ksud >/dev/null 2>&1; then
	KSUD=$(command -v ksud)
fi

if [ -z "$KSUD" ]; then
	log "MISS ksud, 无法读取名单"
	exit 0
fi

cfg=$("$KSUD" module config --internal "$MODID" get uids 2>/dev/null)
cfg_rc=$?
cfg=$(printf '%s' "$cfg" | tr -d '\r')

if [ "$cfg_rc" -ne 0 ]; then
	log "no uids configured, uid_guard stays off"
	# 开机阶段 ksud 配置接口偶尔晚就绪，给一次 60 秒后的兜底；真未配置时
	# 兜底会读到同样的结果并退出，不会循环。
	if [ "$RUN_REASON" = "boot" ]; then
		schedule_retry
	fi
	exit 0
fi

TOKENS=$(printf '%s' "$cfg" | tr ',' '\n')
log "source=ksud-config"

if [ -z "$(printf '%s' "$TOKENS" | tr -d '[:space:]')" ]; then
	if [ "$RUN_REASON" = "boot" ]; then
		rm -f "$MARKER" 2>/dev/null
		log "empty uid list, uid_guard stays off"
	elif [ -f "$MARKER" ]; then
		log "empty uid list -> clearing previous injection"
		inject_list "99999" 1
		log "result=$RESULT"
		if [ "$RUN_REASON" != "retry" ]; then
			schedule_retry
		fi
	else
		log "empty uid list, nothing to clear"
	fi
	exit 0
fi

# 等 PackageManagerService 把 packages.list 写出来（最多约 60 秒）
i=0
while [ "$i" -lt 30 ]; do
	if [ -r "$PLIST" ] && [ -s "$PLIST" ]; then
		break
	fi
	i=$((i + 1))
	sleep 2
done

# 包名 -> base uid（user 0）
uid_of() {
	pkg="$1"

	if [ -r "$PLIST" ]; then
		u=$(awk -v p="$pkg" '$1 == p { print $2; exit }' "$PLIST" 2>/dev/null)
		if [ -n "$u" ]; then
			echo "$u"
			return 0
		fi
	fi

	if command -v pm >/dev/null 2>&1; then
		esc=$(echo "$pkg" | sed 's/[.]/\\./g')
		u=$(pm list packages -U --user 0 2>/dev/null |
			sed -n "s/^package:$esc uid:\\([0-9][0-9]*\\)\$/\\1/p" |
			head -n 1)
		if [ -n "$u" ]; then
			echo "$u"
			return 0
		fi
	fi

	return 1
}

LIST=""
while IFS= read -r line || [ -n "$line" ]; do
	line=$(echo "$line" | tr -d ' \t\r')
	[ -z "$line" ] && continue

	case "$line" in
	*[!0-9]*)
		u=$(uid_of "$line") || {
			log "MISS pkg: $line"
			continue
		}
		;;
	*)
		u="$line"
		;;
	esac

	case ",$LIST," in
	*",$u,"*) ;;
	*) LIST="${LIST:+$LIST,}$u" ;;
	esac
done <<TOKENS_EOF
$TOKENS
TOKENS_EOF

if [ -z "$LIST" ]; then
	log "empty uid list (no package resolved), nothing to inject"
	if [ "$RUN_REASON" != "boot" ] && [ -f "$MARKER" ]; then
		log "all selected packages unresolved -> clearing previous injection"
		inject_list "99999" 1
		log "result=$RESULT"
	fi
	# 包名暂时解析不到（PM 未就绪、应用刚安装）时也兜底一次。
	if [ "$RUN_REASON" != "retry" ]; then
		schedule_retry
	fi
	exit 0
fi

log "uids=$LIST"
inject_list "$LIST" 0
log "result=$RESULT"

# 兜底只做一次：retry 自己不再排 retry，避免无限循环。
if [ "$RUN_REASON" != "retry" ]; then
	case "$RESULT" in
		injected|failed) schedule_retry ;;
	esac
fi

exit 0
