#!/bin/bash
# ---------------------------------------------------------------------------
# PCA9547 (multiplexer I2C, 8 canais) — activacao GENERICA em qualquer Linux
#
# Nao recompila kernel nem toca em device tree. O driver i2c-mux-pca954x ja
# vem na generalidade dos kernels de distribuicao (como modulo ou builtin),
# seja qual for o SoC. A ligacao do chip ao driver e feita em runtime via
# sysfs:
#
#   echo pca9547 0x70 > /sys/bus/i2c/devices/i2c-N/new_device
#
# DIFERENCA IMPORTANTE FACE A VERSAO ANTERIOR:
#   O driver, quando instanciado por sysfs, NAO verifica se o chip existe —
#   cria os 8 canais na mesma e eles ficam la mesmo com o mux desligado.
#   Este script SONDA o endereco antes de instanciar, e a unidade systemd
#   criada pelo --persist faz o mesmo no arranque. Resultado:
#
#     mux ligado   no arranque -> sonda encontra -> canais aparecem
#     mux desligado no arranque -> sonda nao encontra -> canais NAO aparecem
#
#   Limitacao honesta: se desligares o mux com a placa ja a correr, os canais
#   ficam ate ao proximo arranque ou ate correres --unbind. Nem este metodo
#   nem um overlay de device tree detectam remocao a quente.
#
# Uso:
#   sudo ./setup_multiplexer.sh                  # auto-detecta o barramento
#   sudo ./setup_multiplexer.sh --bus 0          # forca /dev/i2c-0
#   sudo ./setup_multiplexer.sh --addr 0x71      # outro endereco do chip
#   sudo ./setup_multiplexer.sh --bus 0 --persist  # + arranque automatico
#   sudo ./setup_multiplexer.sh --unbind --bus 0 # remove a instancia
#   sudo ./setup_multiplexer.sh --unpersist      # remove o arranque automatico
#   sudo ./setup_multiplexer.sh --force --bus 0  # instancia sem sondar
# ---------------------------------------------------------------------------
set -euo pipefail

CHIP="pca9547"
ADDR="0x70"
BUS=""
PERSIST=0
UNPERSIST=0
UNBIND=0
FORCE=0
BOOT=0

UNIT_NAME="i2c-mux-${CHIP}.service"
UNIT="/etc/systemd/system/$UNIT_NAME"
SELF="$(readlink -f "$0")"

ok()   { printf '  \033[32m[OK]\033[0m %s\n' "$*"; }
info() { printf '  \033[36m[..]\033[0m %s\n' "$*"; }
warn() { printf '  \033[33m[AVISO]\033[0m %s\n' "$*"; }
die()  { printf '  \033[31m[ERRO]\033[0m %s\n' "$*" >&2; exit 1; }
step() { printf '\n\033[1m== %s ==\033[0m\n' "$*"; }

while [ $# -gt 0 ]; do
    case "$1" in
        --bus)       BUS="$2"; shift 2 ;;
        --addr)      ADDR="$2"; shift 2 ;;
        --chip)      CHIP="$2"; shift 2 ;;
        --persist)   PERSIST=1; shift ;;
        --unpersist) UNPERSIST=1; shift ;;
        --unbind)    UNBIND=1; shift ;;
        --force)     FORCE=1; shift ;;
        --boot)      BOOT=1; shift ;;
        -h|--help)
            sed -n '2,/^# ----/p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) die "Argumento desconhecido: $1 (usa --help)" ;;
    esac
done

[ "$(id -u)" -eq 0 ] || die "Corre como root (sudo)."

ADDR_DEC="$((ADDR))"
ADDR_2HEX="$(printf '%02x' "$ADDR_DEC")"

# Sonda um endereco unico num barramento. Devolve 0 se algo responde
# (incluindo 'UU', ou seja, ja reclamado por um driver).
probe_addr() {
    local bus="$1" out
    out="$(i2cdetect -y "$bus" "$ADDR_DEC" "$ADDR_DEC" 2>/dev/null)" || return 1
    printf '%s\n' "$out" | tail -n +2 | sed 's/^[0-9a-fA-F]*://' \
        | grep -qiE "($ADDR_2HEX|UU)"
}

# --------------------------------------------------------------------------
# --unpersist: remover so o arranque automatico
# --------------------------------------------------------------------------
if [ "$UNPERSIST" -eq 1 ]; then
    if [ -f "$UNIT" ]; then
        systemctl disable --now "$UNIT_NAME" >/dev/null 2>&1 || true
        rm -f "$UNIT"
        systemctl daemon-reload
        ok "arranque automatico removido ($UNIT)"
    else
        info "nao havia unidade $UNIT para remover"
    fi
    exit 0
fi

# --------------------------------------------------------------------------
step "1/5  Ferramentas e driver"
command -v i2cdetect >/dev/null || die "i2c-tools nao instalado. Ex.: apt install i2c-tools"

if lsmod 2>/dev/null | grep -q '^i2c_mux_pca954x'; then
    ok "modulo i2c-mux-pca954x carregado"
elif [ -d /sys/module/i2c_mux_pca954x ]; then
    ok "driver embutido no kernel (builtin)"
elif modprobe i2c-mux-pca954x 2>/dev/null; then
    ok "modulo i2c-mux-pca954x carregado agora"
else
    die "driver i2c-mux-pca954x indisponivel neste kernel.
         Confirma com: modinfo i2c-mux-pca954x"
fi

# --------------------------------------------------------------------------
step "2/5  Barramento I2C"

# Em modo --boot o barramento pode ainda nao existir; espera um pouco.
if [ "$BOOT" -eq 1 ] && [ -n "$BUS" ]; then
    for _ in $(seq 1 20); do
        [ -d "/sys/bus/i2c/devices/i2c-$BUS" ] && break
        sleep 0.5
    done
fi

if [ -z "$BUS" ]; then
    info "nenhum --bus indicado, a sondar todos os barramentos por $ADDR"
    for dev in /sys/bus/i2c/devices/i2c-*; do
        [ -e "$dev/new_device" ] || continue
        n="$(basename "$dev" | sed 's/^i2c-//')"
        if probe_addr "$n"; then
            BUS="$n"
            break
        fi
    done
    [ -n "$BUS" ] || die "Nada respondeu em $ADDR em nenhum barramento.
         O mux esta ligado e alimentado? Confirma com: i2cdetect -y <N>
         Os pinos A0/A1/A2 do PCA9547 podem po-lo entre 0x70 e 0x77."
fi

DEV="/sys/bus/i2c/devices/i2c-$BUS"
[ -d "$DEV" ] || die "$DEV nao existe. 'i2cdetect -l' para ver os validos."
ok "a usar /dev/i2c-$BUS"

INSTANCE_PATH="$DEV/$BUS-00$ADDR_2HEX"

# --------------------------------------------------------------------------
if [ "$UNBIND" -eq 1 ]; then
    step "3/5  Remover dispositivo"
    [ -e "$DEV/delete_device" ] || die "delete_device nao existe em $DEV."
    if [ ! -e "$INSTANCE_PATH" ]; then
        info "nao ha instancia em $INSTANCE_PATH — nada a remover"
        exit 0
    fi
    echo "$ADDR" > "$DEV/delete_device" \
        || die "Falha a remover $CHIP de i2c-$BUS/$ADDR."
    ok "instancia removida; os canais i2c-mux devem ter desaparecido"
    exit 0
fi

# --------------------------------------------------------------------------
step "3/5  Sondar e instanciar"

if [ -e "$INSTANCE_PATH" ]; then
    ok "ja instanciado em $INSTANCE_PATH — nada a fazer"
elif [ "$FORCE" -eq 0 ] && ! probe_addr "$BUS"; then
    MSG="nada responde em $ADDR no i2c-$BUS — o mux nao esta ligado."
    if [ "$BOOT" -eq 1 ]; then
        # No arranque isto e um resultado legitimo, nao um erro:
        # sem mux ligado, nao se criam canais fantasma.
        info "$MSG Nada instanciado."
        exit 0
    fi
    die "$MSG
         Liga-o e tenta outra vez, ou usa --force para instanciar mesmo assim
         (mas isso cria os 8 canais sem chip do outro lado)."
else
    echo "$CHIP $ADDR" > "$DEV/new_device" \
        || die "Falha a escrever em $DEV/new_device."
    ok "$CHIP instanciado em i2c-$BUS/$ADDR"
fi

# --------------------------------------------------------------------------
step "4/5  Verificacao"
sleep 0.3

CHANNELS=0
[ -d "$INSTANCE_PATH" ] && \
    CHANNELS="$(find "$INSTANCE_PATH" -maxdepth 1 -type d -name 'i2c-*' 2>/dev/null | wc -l)"

if [ "$CHANNELS" -eq 8 ]; then
    ok "8 canais criados sob $INSTANCE_PATH"
else
    warn "esperava 8 canais, encontrei $CHANNELS."
fi

info "adaptadores i2c-mux visiveis:"
i2cdetect -l 2>/dev/null | grep -i mux || warn "nenhum adaptador mux listado"

# --------------------------------------------------------------------------
step "5/5  Arranque automatico"
if [ "$PERSIST" -eq 1 ]; then
    cat > "$UNIT" <<EOF
[Unit]
Description=Instancia o mux I2C $CHIP em i2c-$BUS/$ADDR, se estiver presente
After=systemd-udev-settle.service
Wants=systemd-udev-settle.service

[Service]
Type=oneshot
ExecStart=$SELF --boot --bus $BUS --addr $ADDR --chip $CHIP
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable "$UNIT_NAME" >/dev/null
    ok "unidade criada e activada: $UNIT
         No arranque ela SONDA primeiro. Sem mux ligado, nao cria nada.
         Para remover:  sudo $SELF --unpersist"
elif [ "$BOOT" -eq 0 ]; then
    info "sem --persist: isto perde-se no proximo reboot."
fi

if [ "$BOOT" -eq 0 ]; then
cat <<FIM

  Comportamento a partir de agora:

    mux ligado    + reboot  ->  canais aparecem
    mux desligado + reboot  ->  canais NAO aparecem
    mux desligado sem reboot->  canais ficam ate --unbind ou reboot

  Testar a comutacao a serio (liga um sensor a um canal):

    i2cdetect -l              # ve o numero dos canais (chan_id 0..7)
    sudo i2cdetect -y <N>     # o sensor so deve aparecer no canal certo

  Desfazer:  sudo $SELF --unbind --bus $BUS
             sudo $SELF --unpersist

FIM
fi