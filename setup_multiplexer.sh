#!/bin/bash
# Script de automação para instalação do PCA9547 no ODROID-C4
# Interrompe o script imediatamente se algum comando falhar
set -e 

echo "==== 1. Preparar Ambiente ===="
sudo apt update
sudo apt install -y libncurses5-dev libncursesw5-dev device-tree-compiler git

echo "==== 2. Obter Código-Fonte ===="
if [ -d "linux" ]; then
    echo "Pasta 'linux' já existe. A ignorar o git clone..."
else
    git clone --depth 1 https://github.com/hardkernel/linux.git -b odroidg12-4.9.y
fi

cd linux

echo "==== 3. Configurar Kernel Automaticamente ===="
make odroidc4_defconfig

# A magia: injeta a ativação do módulo PCA954x sem abrir o menu visual
./scripts/config -m CONFIG_I2C_MUX_PCA954x
# Aplica a alteração silenciosamente
make olddefconfig

echo "==== 4. Compilar Kernel (Isto vai demorar ~45 minutos) ===="
make -j4
sudo make modules_install

echo "==== 5. Atualizar Ficheiros de Boot ===="
sudo cp -f arch/arm64/boot/Image.gz /media/boot/
sudo cp -f arch/arm64/boot/dts/amlogic/meson64_odroidc4.dtb /media/boot/amlogic/

echo "==== 6. Configurar Device Tree ===="
DTB="/media/boot/amlogic/meson64_odroidc4.dtb"
MUX="/soc/cbus@ffd00000/i2c@1d000/i2c-mux@70"

# O "|| true" evita que o script crashe se o nó já existir de uma execução anterior
sudo fdtput -c $DTB $MUX 2>/dev/null || true 
sudo fdtput -t s $DTB $MUX compatible "nxp,pca9547"
sudo fdtput -t x $DTB $MUX reg 0x70
sudo fdtput -t x $DTB $MUX \#address-cells 0x1
sudo fdtput -t x $DTB $MUX \#size-cells 0x0
sudo fdtput -t s $DTB $MUX i2c-mux-idle-disconnect

for i in {0..7}; do
    sudo fdtput -c $DTB $MUX/i2c@$i 2>/dev/null || true
    sudo fdtput -t x $DTB $MUX/i2c@$i reg $i
    sudo fdtput -t x $DTB $MUX/i2c@$i \#address-cells 0x1
    sudo fdtput -t x $DTB $MUX/i2c@$i \#size-cells 0x0
    sudo fdtput -t s $DTB $MUX/i2c@$i i2c-mux-idle-disconnect
done

echo "==== 7. Sincronizar Disco ===="
sudo sync

echo "====================================================="
echo "✅ Instalação concluída com sucesso!"
echo "Executa 'sudo reboot' para aplicar as alterações."
echo "====================================================="