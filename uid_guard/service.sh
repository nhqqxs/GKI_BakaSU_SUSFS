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
# 名单为空 / 解析失败时保持功能关闭（fail-open），不会退化成“全量隐藏”。
#
# 注入器只在启动时短暂加载：名单写进内核后立即 rmmod，避免在
# /proc/modules、/sys/module 里留下常驻模块痕迹（名单本身不随卸载丢失）。

MODDIR=${0%/*}
LOG="$MODDIR/last_boot.log"
KO="$MODDIR/ko/uid_guard_cfg.ko"
PLIST=/data/system/packages.list
MODID=uid_guard

[ -f "$KO" ] || KO="$MODDIR/uid_guard_cfg.ko"

echo "[$(date '+%Y-%m-%d %H:%M:%S')] uid_guard boot" > "$LOG"

if [ ! -f "$KO" ]; then
	echo "MISS ko: $KO" >> "$LOG"
	exit 0
fi

# ---------------------------------------------------------------- ksud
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
	echo "MISS ksud, 无法读取名单" >> "$LOG"
	exit 0
fi

# ---------------------------------------------------------------- 名单
cfg=$("$KSUD" module config --internal "$MODID" get uids 2>/dev/null)
cfg_rc=$?
cfg=$(printf '%s' "$cfg" | tr -d '\r')

if [ "$cfg_rc" -ne 0 ]; then
	# 键不存在 = 还没在页面里勾选过任何应用
	echo "no uids configured, uid_guard stays off" >> "$LOG"
	exit 0
fi

TOKENS=$(printf '%s' "$cfg" | tr ',' '\n')
echo "source=ksud-config" >> "$LOG"

if [ -z "$(printf '%s' "$TOKENS" | tr -d '[:space:]')" ]; then
	echo "empty uid list, uid_guard stays off" >> "$LOG"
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
			echo "MISS pkg: $line" >> "$LOG"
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
	echo "empty uid list, uid_guard stays off" >> "$LOG"
	exit 0
fi

echo "uids=$LIST" >> "$LOG"

# 允许重复执行：先卸载旧实例
if lsmod 2>/dev/null | grep -q '^uid_guard_cfg'; then
	rmmod uid_guard_cfg 2>/dev/null
fi

# 只使用 ksud insmod。
#
# 5.10 GKI 开了 CONFIG_TRIM_UNUSED_KSYMS：uid_guard_set 只被本模块引用，
# 裁剪表在模块编译前生成，导致 __ksymtab 条目被裁掉，toybox 的 insmod
# 会报 unknown symbol；ksud insmod 能正常加载。
#
# 模块 init 会返回错误码，因此 insmod 的退出码就代表“注入是否成功”，
# 不需要读 dmesg。
loaded=0

if "$KSUD" insmod "$KO" uids="$LIST" 2>>"$LOG"; then
	loaded=1
	echo "injected via ksud: $KSUD" >> "$LOG"
else
	echo "ksud insmod failed (init returned error)" >> "$LOG"
fi

# 名单已经写进内核（vmlinux 里的静态双缓冲），注入器不需要常驻：
# 卸载后 /proc/modules 与 /sys/module/uid_guard_cfg 都不再存在，
# 功能不受影响；改名单时重跑本脚本即可（上面会先 rmmod 再加载）。
if [ "$loaded" -eq 1 ]; then
	if rmmod uid_guard_cfg 2>/dev/null; then
		echo "injected, injector unloaded" >> "$LOG"
	else
		echo "injected, rmmod failed (injector stays loaded)" >> "$LOG"
	fi
fi

# 不再把 dmesg 落盘：注入成功后注入器已卸载，模块目录里无需再留日志副本；
# 需要排错时用 root 手动执行 dmesg。
if [ "$loaded" -eq 1 ]; then
	echo "result=injected" >> "$LOG"
else
	echo "result=failed" >> "$LOG"
fi

exit 0
