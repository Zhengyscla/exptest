#!/system/bin/sh
# =============================================================================
# ghostlock.sh — OXF-AN00 (HONOR V30 / Kirin 990 5G / 5.10.43) 四模式入口
#
#   1) root shell        —— 用 ghostlock 提权并进入 root shell
#   2) Magisk 接管       —— live 安装 Magisk 31.x + 授权当前 shell
#   3) KernelSU 接管     —— 尝试 ksud late-load / insmod 设备专用 kernelsu.ko
#   4) APatch 接管       —— 尝试 apd late-load / insmod KernelPatch 模块
#
# 用法（设备上）:
#   sh /data/local/tmp/ghostlock.sh         交互菜单
#   sh /data/local/tmp/ghostlock.sh 1       直接进入 root shell
#   sh /data/local/tmp/ghostlock.sh 2       直接 Magisk 接管
#   sh /data/local/tmp/ghostlock.sh 3|4     KernelSU / APatch 接管
#   sh /data/local/tmp/ghostlock.sh 0       只看状态
#
# 依赖:
#   /data/local/tmp/ghostlock            单文件提权入口（必需）
#   /data/local/tmp/magisk-adb/setup.sh  Magisk payload（模式 2，必需）
#
# 可选（模式 3/4 的内核模块路径，按需自备）:
#   KSU_KO=/data/local/tmp/ksu/kernelsu.ko     设备专用 KernelSU 模块
#   KERNELPATCH_KO=/data/local/tmp/kp/kernelpatch.ko
#   /data/local/tmp/load_ko_lio + kernelsu_lio.ko   LIO 系 KSU 加载钩子
#     —— 设 KSU_LOAD=1 时由 exploit 的 rootsvc 在 permissive 窗口里加载；
#        该路径每个 boot 只能用一次，必须在“重启后第一次提权”时走。
#
# 重要事实（本机实测）:
#   · KernelSU 3.3.1 的 late-load 只带 GKI 的 kernelsu.ko
#     （android12-5.10 … android17-6.18）；本机是华为 vendor 5.10.43，
#     无法解析 KMI，命令会“返回 0 但什么都没加载”。
#   · APatch 11289 的 late-load 同理，内嵌 _kernelpatch.ko 也是按 GKI KMI 的。
#   所以 3/4 在没有“本内核专用 .ko”时无法真正接管 —— 脚本会如实报告，
#   不会把“没加载”说成成功。
# =============================================================================
set -u

GL="${GHOSTLOCK_BIN:-/data/local/tmp/ghostlock}"
MAGISK_DIR="${MAGISK_DIR:-/data/local/tmp/magisk-adb}"
LOG="${GL_LOG:-/data/local/tmp/ghostlock.sh.log}"

KSUD="${KSUD:-}"
APD="${APD:-}"
KSU_KO="${KSU_KO:-}"
KERNELPATCH_KO="${KERNELPATCH_KO:-}"
KSU_LOADER="${KSU_LOADER:-/data/local/tmp/load_ko_lio}"
KSU_LIO_KO="${KSU_LIO_KO:-/data/local/tmp/kernelsu_lio.ko}"
FIX_POLICY="${FIX_POLICY:-0}"
QUIET="${QUIET:-0}"

SHELL_UID="$(id -u 2>/dev/null || echo 2000)"

# ---------------------------------------------------------------- helpers ----
log() {
  if [ "$QUIET" != "1" ]; then
    printf '%s\n' "$*"
  fi
  printf '%s\n' "$*" >>"$LOG" 2>/dev/null
}

die() {
  log "[!] $*"
  exit 1
}

log "==== $(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo run) uid=$SHELL_UID ===="

root_up() {
  [ -x "$GL" ] || return 1
  "$GL" --status >/dev/null 2>&1
}

asroot() { # asroot "命令字符串"
  "$GL" -c "$1"
}

run_root() { # run_root "命令字符串"  -> 输出带缩进并写日志；返回命令退出码
  log "    \$ $1"
  _tmp="/data/local/tmp/.gl_out.$$"
  "$GL" -c "$1" >"$_tmp" 2>&1
  _rc=$?
  _shown="$(grep -v '^ghostlock: 本 boot 的 root 中继已在' "$_tmp" 2>/dev/null)"
  if [ -n "$_shown" ]; then
    printf '%s\n' "$_shown" | sed 's/^/    /'
    printf '%s\n' "$_shown" | sed 's/^/    /' >>"$LOG" 2>/dev/null
  elif [ "$_rc" -eq 0 ]; then
    log "    (无输出)"
  fi
  cp -f "$_tmp" /data/local/tmp/.ghostlock_last_output 2>/dev/null
  rm -f "$_tmp"
  return $_rc
}

# 开机后等系统稳定再打：实测在 uptime ~25s 时触发会 panic 重启，
# 而 uptime >=150s 的几次都是第 1 轮命中（上游脚本同样是 boot_completed=1
# 且 uptime>120 才开打）。SKIP_WAIT=1 可跳过。
wait_boot_settled() {
  [ "${SKIP_WAIT:-0}" = "1" ] && { log "[*] SKIP_WAIT=1，跳过开机稳定等待"; return 0; }
  _i=0
  while [ "$_i" -lt 60 ]; do
    _bc="$(getprop sys.boot_completed 2>/dev/null)"
    _up="$(cut -d' ' -f1 /proc/uptime 2>/dev/null | cut -d. -f1)"
    case "$_up" in ''|*[!0-9]*) _up=0 ;; esac
    if [ "$_bc" = "1" ] && [ "$_up" -ge 120 ]; then
      [ "$_i" -gt 0 ] && log "[*] 系统已稳定（uptime=${_up}s）"
      return 0
    fi
    [ "$_i" -eq 0 ] && log "[*] 等待系统稳定（boot_completed=$_bc uptime=${_up}s，目标 >=120s）..."
    _i=$((_i + 1))
    sleep 5
  done
  log "[!] 等待超时，继续尝试"
  return 0
}

ensure_root() {
  if root_up; then
    log "[+] root 中继已在（@wlz_hu_v3）"
    return 0
  fi
  [ -x "$GL" ] || die "找不到 $GL：先把 ghostlock push 到 /data/local/tmp 并 chmod 755"
  wait_boot_settled
  log "[*] 提权中（约 15-40 秒，首次运行会做 KASLR + CFI + cred 替换）..."
  if ! "$GL" --exploit-only >>"$LOG" 2>&1; then
    log "[!] 提权失败，详情见 $LOG"
    die "本轮失败；如提示已污染请重启后再试"
  fi
  root_up || die "exploit 返回成功但中继没起来"
  log "[+] root 中继就绪"
}

# ---------------------------------------------------------------- 状态 ------
status() {
  printf '\n'
  printf '  relay        : '
  if root_up; then printf 'UP (@wlz_hu_v3)\n'; else printf 'DOWN\n'; fi
  printf '  selinux      : %s\n' "$(getenforce 2>/dev/null || echo '?')"

  printf '  magisk       : '
  if root_up && asroot "/debug_ramdisk/magisk -v" 2>/dev/null | head -1 | grep -q MAGISK; then
    asroot "/debug_ramdisk/magisk -v" 2>/dev/null | head -1
  else
    printf '未接管\n'
  fi

  printf '  kernelsu     : '
  if grep -q '^kernelsu[[:space:]]' /proc/modules 2>/dev/null; then
    printf '模块已加载'
    grep '^kernelsu[[:space:]]' /proc/modules | head -1
  else
    K="$(find_ksud)"
    if [ -n "$K" ]; then printf '未接管（ksud: %s）\n' "$K"; else printf '未安装 daemon\n'; fi
  fi

  printf '  apatch       : '
  if grep -qE '^(kernelpatch|kpatch)[[:space:]]' /proc/modules 2>/dev/null; then
    printf '模块已加载'
    grep -E '^(kernelpatch|kpatch)[[:space:]]' /proc/modules | head -1
  else
    A="$(find_apd)"
    if [ -n "$A" ]; then printf '未接管（apd: %s）\n' "$A"; else printf '未安装 daemon\n'; fi
  fi

  printf '  已装管理器   : '
  pm list packages 2>/dev/null | grep -E 'magisk|kernelsu|apatch|sukisu|resukisu|bakasu' | sed 's/package://' | tr '\n' ' '
  printf '\n'
  printf '  日志         : %s\n\n' "$LOG"
}

find_ksud() {
  if [ -n "$KSUD" ] && [ -x "$KSUD" ]; then printf '%s\n' "$KSUD"; return 0; fi
  for p in /data/local/tmp/ksud /data/adb/ksu/bin/ksud /data/adb/ksud; do
    [ -x "$p" ] && { printf '%s\n' "$p"; return 0; }
  done
  # /data/app/~~xxx 一般 shell 不可读，有 root 时用 root 查
  if root_up; then
    asroot "find /data/app -path '*/lib/arm64/libksud.so' 2>/dev/null | head -n 1" 2>/dev/null
  else
    find /data/app -path '*/lib/arm64/libksud.so' 2>/dev/null | head -n 1
  fi
}

find_apd() {
  if [ -n "$APD" ] && [ -x "$APD" ]; then printf '%s\n' "$APD"; return 0; fi
  for p in /data/local/tmp/apd /data/adb/ap/bin/apd /data/adb/apd; do
    [ -x "$p" ] && { printf '%s\n' "$p"; return 0; }
  done
  if root_up; then
    asroot "find /data/app -path '*/lib/arm64/libapd.so' 2>/dev/null | head -n 1" 2>/dev/null
  else
    find /data/app -path '*/lib/arm64/libapd.so' 2>/dev/null | head -n 1
  fi
}

module_loaded() { grep -q "^$1[[:space:]]" /proc/modules 2>/dev/null; }

run_stages() { # run_stages <daemon> <name>
  [ -n "$1" ] || return 0
  log "[*] 触发 $2 三段启动脚本"
  for st in post-fs-data services boot-completed; do
    if run_root "'$1' $st" >/dev/null 2>&1; then
      log "    $st ok"
    else
      log "    $st rc=$?"
    fi
  done
}

# SELinux policy 修复（可选）。之所以需要：hvc3 伪造 policydb 之后，
# 内核里 policy 的 netlink 能力位（byte 23 的 bit30/31）可能被破坏，
# 某些管理器加载模块前会重新 load_policy。默认不开，FIX_POLICY=1 才做。
fix_policy() {
  command -v load_policy >/dev/null 2>&1 || { log "    (无 load_policy，跳过)"; return 1; }
  _p="/data/local/tmp/.gl_policy.$$"
  cat /sys/fs/selinux/policy >"$_p" 2>/dev/null || { rm -f "$_p"; return 1; }
  _cfg="$(od -An -tu1 -j23 -N1 "$_p" 2>/dev/null | tr -d ' ')"
  if [ -z "$_cfg" ]; then rm -f "$_p"; return 1; fi
  _new=$((_cfg | 192))
  _oct="$(printf '%03o' "$_new")"
  printf "\\$_oct" | dd of="$_p" bs=1 seek=23 count=1 conv=notrunc 2>/dev/null
  if load_policy "$_p" >>"$LOG" 2>&1; then
    log "    policy 已重载（netlink 位已修复）"
    _rc=0
  else
    log "    load_policy 失败"
    _rc=1
  fi
  rm -f "$_p"
  return $_rc
}

# ---------------------------------------------------------------- 模式 1 ----
mode_shell() {
  ensure_root || exit 1
  log "[*] 进入 root shell（输入 exit 或 Ctrl-D 退出）"
  if [ -t 0 ]; then
    exec "$GL"
  fi
  log "[!] 当前 stdin 不是 tty：改用 adb shell -tt 可获得交互 shell；下面按行执行"
  exec "$GL"
}

# ---------------------------------------------------------------- 模式 2 ----
mode_magisk() {
  ensure_root || exit 1
  log "[*] Magisk 接管：检查 payload"
  if [ ! -f "$MAGISK_DIR/setup.sh" ]; then
    die "缺少 $MAGISK_DIR/setup.sh（把 IonStack-EBG/repro/payload 的内容推到该目录）"
  fi
  log "[*] 执行 live 安装（会停/起 zygote，屏幕会闪一下）"
  run_root "sh $MAGISK_DIR/setup.sh up"
  _rc=$?

  log "[*] 授权当前 shell uid=$SHELL_UID"
  run_root "/debug_ramdisk/magisk --sqlite 'INSERT OR REPLACE INTO policies (uid,policy,until,logging,notification) VALUES($SHELL_UID,2,0,1,1)'" >/dev/null 2>&1 || true

  log "[*] 验证"
  _v="$(asroot "/debug_ramdisk/magisk -v" 2>/dev/null | head -1)"
  if printf '%s' "$_v" | grep -q 'MAGISK'; then
    log "    magisk -v   : $_v"
  else
    log "    [!] magisk 未就绪（$_v）"
    return 1
  fi
  if asroot "pidof magiskd" >/dev/null 2>&1; then
    log "    magiskd     : 运行中"
  else
    log "    [!] magiskd 未运行"
  fi
  log "    现在可执行: adb shell su -c id"
  return $_rc
}

# ---------------------------------------------------------------- 模式 3 ----
mode_ksu() {
  # KSU_LOAD 钩子必须在“本 boot 第一次提权”时用，否则 rootsvc 已经跑过了
  if ! root_up && [ -x "$KSU_LOADER" ] && [ -f "$KSU_LIO_KO" ]; then
    wait_boot_settled
    log "[*] 检测到 LIO 系 KSU 加载钩子：以 KSU_LOAD=1 提权并在 permissive 窗口内加载"
    log "    $KSU_LOADER $KSU_LIO_KO"
    if KSU_LOAD=1 "$GL" --exploit-only >>"$LOG" 2>&1; then
      log "[+] 提权完成（KSU_LOAD 已传递）"
    else
      die "带 KSU_LOAD 的提权失败，见 $LOG"
    fi
  else
    ensure_root || exit 1
    if [ -x "$KSU_LOADER" ] && [ -f "$KSU_LIO_KO" ]; then
      log "[!] 本 boot 已经提权过：KSU_LOAD 钩子只能在下一次开机后第一次运行时生效"
      log "    需要的话：adb reboot，然后重新跑本脚本的模式 3"
    fi
  fi

  K="$(find_ksud)"
  if [ -z "$K" ]; then
    die "找不到 ksud（装 KernelSU/其分支的管理器，或把 ksud 放到 /data/local/tmp/ksud）"
  fi
  chmod 755 "$K" 2>/dev/null
  log "[*] ksud: $K（$("$K" -V 2>/dev/null | head -1)）"

  if module_loaded kernelsu; then
    log "[+] kernelsu 模块已加载，跳过加载步骤"
  else
    if [ "$FIX_POLICY" = "1" ]; then
      log "[*] 修复 SELinux policy（FIX_POLICY=1）"
      fix_policy || log "    [!] policy 修复失败（继续）"
    fi

    if [ -n "$KSU_KO" ] && [ -f "$KSU_KO" ]; then
      log "[*] 用设备专用模块：ksud insmod $KSU_KO"
      run_root "chmod 644 '$KSU_KO'; '$K' insmod '$KSU_KO'"
      sleep 1
    else
      log "[*] 未提供 KSU_KO：尝试 ksud late-load（GKI 专用，本机很可能不支持）"
      for kmi in "" "android12-5.10" "android13-5.10"; do
        if [ -z "$kmi" ]; then
          run_root "'$K' late-load --allow-shell"
        else
          run_root "'$K' late-load --allow-shell --kmi $kmi"
        fi
        sleep 1
        module_loaded kernelsu && break
      done
    fi
  fi

  if ! module_loaded kernelsu; then
    log ""
    log "[!] KernelSU 未能接管：内核里没有 kernelsu 模块。"
    log "    原因：本机是华为 vendor 5.10.43（无 GKI KMI），而 ksud 内置的"
    log "    kernelsu.ko 是按 android12-5.10 等 GKI KMI 准备的，加载必然失败。"
    log "    可行路径只有两条："
    log "      a) 拿到为本内核编译的 kernelsu.ko，用 KSU_KO=<路径> 重跑模式 3；"
    log "      b) 用 LIO 系 load_ko_lio + kernelsu_lio.ko（KSU_LOAD 钩子），"
    log "         需重启后在第一次提权时执行。"
    return 3
  fi

  log "[+] kernelsu 模块已加载"
  run_stages "$K" ksud
  if [ -d /data/adb/ksu ]; then
    log "    /data/adb/ksu 已存在"
  fi
  log "    现在可执行: su -c id（由 KernelSU 提供）"
  return 0
}

# ---------------------------------------------------------------- 模式 4 ----
mode_apatch() {
  ensure_root || exit 1
  A="$(find_apd)"
  if [ -z "$A" ]; then
    die "找不到 apd（装 APatch，或把 apd 放到 /data/local/tmp/apd）"
  fi
  chmod 755 "$A" 2>/dev/null
  log "[*] apd: $A（$("$A" -V 2>/dev/null | head -1)）"

  if module_loaded kernelpatch || module_loaded kpatch; then
    log "[+] kernelpatch 模块已加载，跳过加载步骤"
  else
    if [ "$FIX_POLICY" = "1" ]; then
      log "[*] 修复 SELinux policy（FIX_POLICY=1）"
      fix_policy || log "    [!] policy 修复失败（继续）"
    fi

    if [ -n "$KERNELPATCH_KO" ] && [ -f "$KERNELPATCH_KO" ]; then
      log "[*] 用设备专用模块：apd insmod $KERNELPATCH_KO"
      run_root "chmod 644 '$KERNELPATCH_KO'; '$A' insmod '$KERNELPATCH_KO'"
      sleep 1
    else
      log "[*] 未提供 KERNELPATCH_KO：尝试 apd late-load（GKI 专用，本机很可能不支持）"
      for kmi in "" "android12-5.10" "android13-5.10"; do
        if [ -z "$kmi" ]; then
          run_root "'$A' late-load"
        else
          run_root "'$A' late-load --kmi $kmi"
        fi
        sleep 1
        module_loaded kernelpatch && break
        module_loaded kpatch && break
      done
    fi
  fi

  if ! module_loaded kernelpatch && ! module_loaded kpatch; then
    log ""
    log "[!] APatch 未能接管：内核里没有 kernelpatch 模块。"
    log "    原因：APatch 的 late-load 同样只带按 GKI KMI 编译的 _kernelpatch.ko，"
    log "    本机 vendor 5.10.43 不在其支持范围；正常路径是 patch boot.img，"
    log "    但本机 bootloader 锁 + AVB，不能改 boot。"
    log "    可行路径：拿到为本内核编译的 kernelpatch.ko，用"
    log "    KERNELPATCH_KO=<路径> 重跑模式 4。"
    return 3
  fi

  log "[+] kernelpatch 模块已加载"
  run_stages "$A" apd
  [ -d /data/adb/ap ] && log "    /data/adb/ap 已存在"
  log "    现在可执行: su -c id（由 APatch 提供）"
  return 0
}

# ---------------------------------------------------------------- 菜单 ------
usage() {
  cat <<EOF
ghostlock.sh — OXF-AN00 四模式入口

  sh $0           交互菜单
  sh $0 1         root shell
  sh $0 2         Magisk 接管
  sh $0 3         KernelSU 接管（需设备专用 kernelsu.ko 或 LIO 钩子）
  sh $0 4         APatch 接管（需设备专用 kernelpatch.ko）
  sh $0 0         状态

环境变量:
  GHOSTLOCK_BIN   ghostlock 路径（默认 /data/local/tmp/ghostlock）
  MAGISK_DIR      Magisk payload 目录（默认 /data/local/tmp/magisk-adb）
  KSU_KO / KERNELPATCH_KO   设备专用内核模块路径
  KSU_LOADER / KSU_LIO_KO   LIO 系 KSU 加载钩子（默认 /data/local/tmp/load_ko_lio、kernelsu_lio.ko）
  FIX_POLICY=1    加载模块前重载 SELinux policy（默认关）
  QUIET=1         只写日志不打印
EOF
}

menu() {
  while :; do
    printf '\n======== ghostlock.sh / OXF-AN00 ========\n'
    printf '  1) root shell\n'
    printf '  2) Magisk 接管 root\n'
    printf '  3) KernelSU 接管 root（尽力）\n'
    printf '  4) APatch 接管 root（尽力）\n'
    printf '  0) 状态\n'
    printf '  q) 退出\n'
    printf '选择: '
    if ! read -r c; then exit 0; fi
    case "$c" in
      1) mode_shell ;;
      2) mode_magisk ;;
      3) mode_ksu ;;
      4) mode_apatch ;;
      0) status ;;
      q|Q|exit) exit 0 ;;
      *) printf '无效选择\n' ;;
    esac
  done
}

case "${1:-}" in
  ""|menu) if [ -t 0 ]; then menu; else usage; exit 2; fi ;;
  0|status) status ;;
  1|shell|root) mode_shell ;;
  2|magisk) mode_magisk; exit $? ;;
  3|ksu|kernelsu) mode_ksu; exit $? ;;
  4|apatch|ap) mode_apatch; exit $? ;;
  -h|--help|help) usage ;;
  *) usage; exit 2 ;;
esac
exit 0
