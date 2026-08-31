#!/bin/bash
# ---------------------------------------------------------------------------
# PCA9547 (multiplexer I2C, 8 canais) — activacao GENERICA em qualquer Linux
#
# Nao recompila kernel nem toca em device tree. O modulo i2c-mux-pca954x ja
# vem pronto na generalidade dos kernels de distribuicao (Ubuntu, Debian,
# Armbian, Raspberry Pi OS, etc.), seja qual for o SoC por baixo. A ligacao
# do chip ao driver e feita EM RUNTIME atraves do sysfs:
#
#   echo pca9547 0x70 > /sys/bus/i2c/devices/i2c-N/new_device
#
# Isto e o que o kernel chama "instanciacao manual de dispositivo I2C" e e
# a forma standard de o fazer quando o dispositivo nao esta descrito no
# device tree/ACPI da placa. Funciona em qualquer barramento i2c-dev
# exposto pelo kernel, seja ele Amlogic, Rockchip, Broadcom, x86, etc.
#
# Uso:
#   sudo ./setup_multiplexer.sh                  # auto-detecta o barramento
#   sudo ./setup_multiplexer.sh --bus 1          # forca /dev/i2c-1
#   sudo ./setup_multiplexer.sh --addr 0x71      # outro endereco do chip
#   sudo ./setup_multiplexer.sh --persist        # cria unidade systemd
#   sudo ./setup_multiplexer.sh --unbind --bus 1 # remove a instancia
# ---------------------------------------------------------------------------
set -euo pipefail

CHIP="pca9547"
ADDR="0x70"
BUS=""
PERSIST=0
UNBIND=0

ok()   { printf '  \033[32m[OK]\033[0m %s\n' "$*"; }
info() { printf '  \033[36m[..]\033[0m %s\n' "$*"; }
warn() { printf '  \033[33m[AVISO]\033[0m %s\n' "$*"; }
die()  { printf '  \033[31m[ERRO]\033[0m %s\n' "$*" >&2; exit 1; }
step() { printf '\n\033[1m== %s ==\033[0m\n' "$*"; }

while [ $# -gt 0 ]; do
    case "$1" in
        --bus)     BUS="$2"; shift 2 ;;
        --addr)    ADDR="$2"; shift 2 ;;
        --chip)    CHIP="$2"; shift 2 ;;
        --persist) PERSIST=1; shift ;;
        --unbind)  UNBIND=1; shift ;;
        -h|--help)
            grep '^#' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) die "Argumento desconhecido: $1 (usa --help)" ;;
    esac
done

[ "$(id -u)" -eq 0 ] || die "Corre como root (sudo)."

# --------------------------------------------------------------------------
step "1/5  Ferramentas e modulo"
command -v i2cdetect >/dev/null || die "i2c-tools nao instalado. Ex.: apt install i2c-tools"

if lsmod | grep -q '^i2c_mux_pca954x'; then
    ok "modulo i2c-mux-pca954x ja carregado"
elif modprobe i2c-mux-pca954x 2>/dev/null; then
    ok "modulo i2c-mux-pca954x carregado agora"
elif [ -d /sys/module/i2c_mux_pca954x ]; then
    ok "driver embutido no kernel (built-in)"
else
    die "modulo i2c-mux-pca954x indisponivel neste kernel.
         'modinfo i2c-mux-pca954x' para confirmar. Se nao existir de todo,
         so resta compilar (CONFIG_I2C_MUX + CONFIG_I2C_MUX_PCA954x=m),
         o que volta a ser especifico da tua arvore de kernel."
fi

# --------------------------------------------------------------------------
step "2/5  Barramento I2C"
ADDR_DEC="$((ADDR))"
ADDR_2HEX="$(printf '%02x' "$ADDR_DEC")"

if [ -z "$BUS" ]; then
    info "nenhum --bus indicado, a sondar todos os barramentos por $ADDR"
    for dev in /sys/bus/i2c/devices/i2c-*; do
        n="$(basename "$dev" | tr -dc '0-9')"
        if i2cdetect -y "$n" 2>/dev/null | grep -qi -- "$ADDR_2HEX"; then
            BUS="$n"
            break
        fi
    done
    [ -n "$BUS" ] || die "Nenhum barramento respondeu em $ADDR.
         Lista os existentes com 'i2cdetect -l' e indica um com --bus N,
         ou confirma que o chip esta bem ligado e alimentado."
fi
DEV="/sys/bus/i2c/devices/i2c-$BUS"
[ -d "$DEV" ] || die "$DEV nao existe. 'i2cdetect -l' para ver os barramentos validos."
ok "a usar /dev/i2c-$BUS"

# --------------------------------------------------------------------------
step "3/5  ${UNBIND:+Remover}${UNBIND:-Instanciar} dispositivo"
INSTANCE_PATH="$DEV/$BUS-00$ADDR_2HEX"

if [ "$UNBIND" -eq 1 ]; then
    [ -e "$DEV/delete_device" ] || die "delete_device nao existe em $DEV."
    echo "$ADDR" > "$DEV/delete_device" 2>/dev/null \
        || die "Falha a remover $CHIP de i2c-$BUS/$ADDR. Estava mesmo instanciado?"
    ok "instancia removida de i2c-$BUS/$ADDR"
    exit 0
fi

if [ -e "$INSTANCE_PATH" ]; then
    warn "ja existe uma instancia em $INSTANCE_PATH — nao volto a criar."
else
    echo "$CHIP $ADDR" > "$DEV/new_device" \
        || die "Falha a escrever em $DEV/new_device.
             Confirma endereco e barramento; ou instancia ja existe com outro nome."
    ok "$CHIP instanciado em i2c-$BUS/$ADDR"
fi

# --------------------------------------------------------------------------
step "4/5  Verificacao"
sleep 0.3
if dmesg | tail -n 50 | grep -qi "pca954"; then
    ok "kernel confirma o probe (ver 'dmesg | grep -i pca954' para detalhe)"
else
    warn "nada recente em dmesg sobre pca954 — pode ser normal se o buffer ja rodou."
fi

N_NEW="$(ls /dev/i2c-* 2>/dev/null | wc -l)"
info "barramentos i2c-dev actualmente visiveis: $N_NEW"
ls /dev/i2c-* 2>/dev/null || true

if [ -d "$INSTANCE_PATH" ]; then
    CHANNELS="$(find "$INSTANCE_PATH" -maxdepth 1 -type d -name 'i2c-*' | wc -l)"
    [ "$CHANNELS" -eq 8 ] && ok "8 canais criados sob $INSTANCE_PATH" \
        || warn "esperava 8 canais, encontrei $CHANNELS. Confirma o chip/variante."
else
    warn "nao encontrei $INSTANCE_PATH para contar canais — confirma manualmente com 'ls /dev/i2c-*'."
fi

# --------------------------------------------------------------------------
step "5/5  Persistencia (opcional)"
if [ "$PERSIST" -eq 1 ]; then
    UNIT=/etc/systemd/system/i2c-mux-pca9547.service
    cat > "$UNIT" <<EOF
[Unit]
Description=Instancia o mux I2C $CHIP em i2c-$BUS/$ADDR
After=sysinit.target
DefaultDependencies=no

[Service]
Type=oneshot
ExecStart=/bin/sh -c 'echo $CHIP $ADDR > $DEV/new_device'
RemainAfterExit=yes

[Install]
WantedBy=sysinit.target
EOF
    systemctl daemon-reload
    systemctl enable i2c-mux-pca9547.service >/dev/null
    ok "unidade systemd criada e activada: $UNIT
         (o caminho /dev/i2c-$BUS assume-se estavel entre arranques;
         confirma isso na tua placa antes de confiar cegamente nisto)"
else
    info "sem --persist: a instanciacao perde-se no proximo reboot.
         Corre este script outra vez, ou repete com --persist."
fi

cat <<FIM

  Feito. Verificacao rapida:

    ls /dev/i2c-*                 # deviam aparecer mais 8 entradas
    i2cdetect -l                  # os novos aparecem como "i2c-mux"
    i2cdetect -y <N>               # sonda um dos canais novos, N e o numero do canal

  Para desfazer:  sudo $0 --unbind --bus $BUS --addr $ADDR

FIM