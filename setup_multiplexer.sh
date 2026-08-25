#!/bin/bash
# ---------------------------------------------------------------------------
# PCA9547 no ODROID-C4 — instalacao do driver I2C mux
#
# Correcao principal face a versao anterior:
#   ./scripts/config CONVERTE O SIMBOLO PARA MAIUSCULAS por defeito.
#   O simbolo real do kernel e  CONFIG_I2C_MUX_PCA954x  (x MINUSCULO).
#   Sem --keep-case era escrito CONFIG_I2C_MUX_PCA954X (X maiusculo), que nao
#   existe no Kconfig; o 'make olddefconfig' descartava-o EM SILENCIO e o
#   driver nunca era compilado, sem qualquer erro no terminal.
#
# Este script falha alto e cedo em vez de continuar em silencio.
# ---------------------------------------------------------------------------
set -euo pipefail

DTB="/media/boot/amlogic/meson64_odroidc4.dtb"
I2C_BUS="/soc/cbus@ffd00000/i2c@1d000"
MUX="$I2C_BUS/i2c-mux@70"
JOBS="$(nproc)"

ok()   { printf '  \033[32m[OK]\033[0m %s\n' "$*"; }
info() { printf '  \033[36m[..]\033[0m %s\n' "$*"; }
die()  { printf '  \033[31m[ERRO]\033[0m %s\n' "$*" >&2; exit 1; }
step() { printf '\n\033[1m== %s ==\033[0m\n' "$*"; }

# --------------------------------------------------------------------------
step "1/7  Ambiente"
sudo apt-get update -qq
sudo apt-get install -y -qq libncurses5-dev libncursesw5-dev device-tree-compiler git bc
command -v fdtput >/dev/null || die "fdtput nao encontrado (pacote device-tree-compiler)."
mountpoint -q /media/boot || die "/media/boot nao esta montado. Monta a particao de arranque primeiro."
ok "dependencias e /media/boot prontos"

# --------------------------------------------------------------------------
step "2/7  Codigo-fonte"
if [ -d linux/.git ]; then
    info "pasta 'linux' ja existe, a reutilizar"
else
    git clone --depth 1 https://github.com/hardkernel/linux.git -b odroidg12-4.9.y
fi
cd linux

DEFCONFIG=odroidc4_defconfig
[ -f "arch/arm64/configs/$DEFCONFIG" ] || DEFCONFIG=odroidg12_defconfig
[ -f "arch/arm64/configs/$DEFCONFIG" ] || die "Nenhum defconfig do ODROID encontrado em arch/arm64/configs/"
ok "defconfig a usar: $DEFCONFIG"

# --------------------------------------------------------------------------
step "3/7  Configuracao do kernel"
make "$DEFCONFIG" >/dev/null

# I2C_MUX primeiro: o menu "Multiplexer I2C Chip support" em
# drivers/i2c/muxes/Kconfig tem 'depends on I2C_MUX'. Sem ele, o simbolo do
# PCA954x nem sequer e visivel e e descartado na mesma.
./scripts/config --keep-case -e CONFIG_I2C
./scripts/config --keep-case -e CONFIG_I2C_CHARDEV
./scripts/config --keep-case -e CONFIG_I2C_MUX
./scripts/config --keep-case -m CONFIG_I2C_MUX_PCA954x

make olddefconfig >/dev/null

# GUARDA CRITICA — e exatamente aqui que a versao anterior falhava calada.
grep -q '^CONFIG_I2C_MUX=[ym]$'            .config || die "CONFIG_I2C_MUX nao ficou activo."
grep -q '^CONFIG_I2C_MUX_PCA954x=[ym]$'    .config \
    || die "CONFIG_I2C_MUX_PCA954x nao sobreviveu ao olddefconfig.
         Confirma que escreveste o simbolo com 'x' MINUSCULO e com --keep-case.
         Valor actual: $(grep -i 'PCA954' .config || echo '<ausente>')"
ok "$(grep -E '^CONFIG_(I2C_MUX|I2C_MUX_PCA954x)=' .config | tr '\n' ' ')"

# --------------------------------------------------------------------------
step "4/7  Compilacao  (~45 min)"
# Alvos explicitos: nem todas as arvores constroem dtbs com o alvo por defeito.
make -j"$JOBS" Image.gz dtbs modules

MODKO=drivers/i2c/muxes/i2c-mux-pca954x.ko
[ -f "$MODKO" ] || die "$MODKO nao foi gerado — o driver nao entrou na compilacao."
ok "modulo compilado: $MODKO"

sudo make modules_install >/dev/null
ok "modulos instalados em /lib/modules/$(make -s kernelrelease)"

# --------------------------------------------------------------------------
step "5/7  Imagem de arranque"
sudo cp -f arch/arm64/boot/Image.gz /media/boot/
sudo cp -f arch/arm64/boot/dts/amlogic/meson64_odroidc4.dtb "$DTB"
ok "Image.gz e .dtb copiados"

# --------------------------------------------------------------------------
step "6/7  Device Tree"
sudo cp -f "$DTB" "${DTB}.bak.$(date +%Y%m%d-%H%M%S)"
ok "backup do .dtb criado"

# O no do barramento pai tem mesmo de existir, senao o fdtput cria uma
# hierarquia fantasma que nunca faz probe.
fdtget "$DTB" "$I2C_BUS" compatible >/dev/null 2>&1 \
    || die "O no $I2C_BUS nao existe neste .dtb. Confirma o caminho com:
         fdtget -l $DTB /soc/cbus@ffd00000"

BUS_STATUS="$(fdtget "$DTB" "$I2C_BUS" status 2>/dev/null || echo 'okay')"
[ "$BUS_STATUS" = "okay" ] || die "O barramento $I2C_BUS esta '$BUS_STATUS'.
         Poe-lo a okay:  sudo fdtput -t s $DTB $I2C_BUS status okay"
ok "barramento pai existe e esta okay"

sudo fdtput -c "$DTB" "$MUX"
sudo fdtput -t s "$DTB" "$MUX" compatible "nxp,pca9547"
sudo fdtput -t x "$DTB" "$MUX" reg 0x70
sudo fdtput -t x "$DTB" "$MUX" '#address-cells' 0x1
sudo fdtput -t x "$DTB" "$MUX" '#size-cells' 0x0
# Propriedade booleana: so faz sentido NO NO DO MUX, nao nos canais filhos.
sudo fdtput "$DTB" "$MUX" i2c-mux-idle-disconnect

for i in {0..7}; do
    sudo fdtput -c "$DTB" "$MUX/i2c@$i"
    sudo fdtput -t x "$DTB" "$MUX/i2c@$i" reg "$i"
    sudo fdtput -t x "$DTB" "$MUX/i2c@$i" '#address-cells' 0x1
    sudo fdtput -t x "$DTB" "$MUX/i2c@$i" '#size-cells' 0x0
done
ok "no do mux e 8 canais escritos"

# Releitura de confirmacao
[ "$(fdtget "$DTB" "$MUX" compatible)" = "nxp,pca9547" ] || die "compatible nao ficou gravado."
fdtget "$DTB" "$MUX/i2c@7" reg >/dev/null || die "canal i2c@7 nao ficou gravado."
ok "device tree verificada por releitura"

# --------------------------------------------------------------------------
step "7/7  Concluir"
sudo sync
cat <<'FIM'

  Instalacao concluida. Reinicia com:  sudo reboot

  Depois do arranque, verifica por esta ordem:

    uname -r                        # confirma que arrancou o kernel novo
    lsmod | grep pca954x            # modulo carregado?
    dmesg | grep -i pca954          # o driver fez probe?
    ls /dev/i2c-*                   # devem aparecer 8 barramentos novos
    i2cdetect -l                    # mostra-os identificados como "i2c-mux"

  Se lsmod nao mostrar nada, carrega a mao:  sudo modprobe i2c-mux-pca954x
  Se so assim funcionar, acrescenta 'i2c-mux-pca954x' a /etc/modules.

FIM