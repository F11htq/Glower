#!/bin/bash
# ==========================================================================
#  Сборка загрузочного образа GlowerOS
#
#  Делает live-ISO: ядро, systemd, оконный сервер labwc и рабочий стол
#  (glower-panel), который стартует сам. Образ грузится с флешки или в виртуальной машине, а из
#  него систему можно установить на диск — мастером внутри самой оболочки.
#
#  Запуск (нужен root):
#     sudo bash linux/mkiso.sh [--out glower.iso]
#
#  Чего образ НЕ делает: не переписывает ядро и драйверы — они берутся у
#  Ubuntu. GlowerOS здесь оболочка и сеанс, а не своя система с нуля.
#  Так же устроены ChromeOS и SteamOS; граница названа честно.
# ==========================================================================
set -euo pipefail

SUITE="${SUITE:-noble}"

# Откуда качать при сборке и что записать в образ — это два разных адреса.
#
# В образ идёт общедоступное зеркало: система поедет к людям, и указывать ей
# на зеркало чужого облака неправильно.
#
# А качаем при сборке оттуда, где быстро. У машин, на которых собирается
# образ, обычно есть своё зеркало под боком, и они настроены на него. Мы же
# ходили на archive.ubuntu.com через полмира: сборка ползла и однажды не
# уложилась в отведённые полтора часа, остановившись на самом первом шаге —
# выкачивании базовых пакетов. Поэтому спрашиваем у самой машины, каким
# зеркалом пользуется она, и берём то же.
#
# Имена здесь латиницей, как и всё в этом файле: он большой, его правят по
# частям, и один кириллический идентификатор среди латинских — приглашение к
# ошибке, которая проявится не сразу.
# Зеркало сборки и зеркало, которое уедет в образ, — разные вещи, и одним
# значением их не описать. Когда мы связали их вместе, сборочное зеркало
# облака попало в готовую систему: людям туда ходить незачем и неблизко.
MIRROR_OUT="${MIRROR_OUT:-http://archive.ubuntu.com/ubuntu}"

find_mirror(){
  # Ubuntu 24.04 хранит источники по-новому, прежние версии — по-старому.
  for f in /etc/apt/sources.list.d/ubuntu.sources /etc/apt/sources.list; do
    [ -r "$f" ] || continue
    u=$(sed -n 's|^URIs:[[:space:]]*\(http[^[:space:]]*\).*|\1|p; s|^deb[[:space:]]\+\(http[^[:space:]]*\).*|\1|p' "$f" \
        | grep -v security | head -1)
    [ -n "$u" ] && { printf '%s' "${u%/}"; return 0; }
  done
  return 1
}

if [ -n "${MIRROR:-}" ]; then
  :                                   # сказали явно — слушаемся
elif MIRROR=$(find_mirror); then
  echo "  зеркало сборки: $MIRROR (взято у этой машины)"
else
  MIRROR="http://archive.ubuntu.com/ubuntu"
fi
WORK="${WORK:-/var/tmp/glower-build}"
OUT="glower.iso"
SRC="$(cd "$(dirname "$0")/.." && pwd)"

while [ $# -gt 0 ]; do
  case "$1" in
    --out) OUT="$2"; shift 2 ;;
    --work) WORK="$2"; shift 2 ;;
    *) echo "неизвестный ключ: $1"; exit 1 ;;
  esac
done

[ "$(id -u)" = 0 ] || { echo "нужен root: sudo bash linux/mkiso.sh"; exit 1; }
for c in debootstrap mksquashfs xorriso grub-mkrescue mformat; do
  command -v "$c" >/dev/null || { echo "нет $c — поставьте:"; \
    echo "  apt install debootstrap squashfs-tools xorriso grub-pc-bin grub-efi-amd64-bin mtools"; exit 1; }
done

ROOTFS="$WORK/rootfs"
ISO="$WORK/iso"
step(){ printf '\n=== %s\n' "$1"; }

# --------------------------------------------------------------------------
step "1/6 базовая система ($SUITE)"
# Основа системы: сперва готовым архивом, и только потом по пакетам.
#
# debootstrap собирает основу, выкачивая сотню пакетов по одному и дожидаясь
# каждого. На быстрой сети это минуты, на медленной — часы: наши сборки
# ползли по строке в минуту и не укладывались в отведённое время дважды.
#
# Ubuntu выкладывает ту же основу одним архивом на тридцать мегабайт. Это одна
# загрузка вместо сотни, и она не зависит от задержек так, как зависит сотня
# отдельных обращений.
#
# debootstrap остаётся запасным путём: архива может не оказаться, а собрать
# образ надо всё равно.
BASE_DIR="https://cdimage.ubuntu.com/ubuntu-base/releases/24.04/release"

fetch_base(){
  # Какой архив там сейчас лежит, мы не угадываем: спрашиваем.
  name=$(curl -fsSL --max-time 60 "$BASE_DIR/" 2>/dev/null \
         | grep -oE 'ubuntu-base-[0-9.]+-base-amd64\.tar\.gz' \
         | sort -V | tail -1)
  [ -n "$name" ] || return 1
  echo "  основа: беру готовый архив $name"
  curl -fSL --max-time 900 -o "$WORK/base.tar.gz" "$BASE_DIR/$name" || return 1
  rm -rf "$ROOTFS"; mkdir -p "$ROOTFS"
  tar -xzf "$WORK/base.tar.gz" -C "$ROOTFS" || return 1
  rm -f "$WORK/base.tar.gz"
  # В архиве свои источники, в новом виде. Ниже мы пишем свои, и два набора
  # сразу — это задвоенные строки и лишние запросы к сети при каждом apt.
  rm -f "$ROOTFS/etc/apt/sources.list.d/ubuntu.sources"
  return 0
}

if [ ! -e "$ROOTFS/.debootstrapped" ]; then
  BASE_OK=0
  if [ -z "${NO_BASE_TARBALL:-}" ] && fetch_base; then
    BASE_OK=1
    echo "  основа: готова из архива"
  else
    echo "  основа: архива нет — собираю по пакетам" >&2
    for try in 1 2; do
      rm -rf "$ROOTFS"; mkdir -p "$ROOTFS"
      echo "  основа: попытка $try из 2, зеркало $MIRROR"
      # Первой попытке даём срок: если зеркало молчит, лучше понять это за
      # сорок минут и сменить его, чем стоять до обрыва всей сборки. Второй
      # срока не ставим — пусть идёт сколько идёт, её прикроет общий срок.
      if [ "$try" = 1 ]; then
        timeout 2400 debootstrap --variant=minbase \
          --include=systemd,systemd-sysv,dbus,ca-certificates \
          "$SUITE" "$ROOTFS" "$MIRROR" && BASE_OK=1
      else
        debootstrap --variant=minbase \
          --include=systemd,systemd-sysv,dbus,ca-certificates \
          "$SUITE" "$ROOTFS" "$MIRROR" && BASE_OK=1
      fi
      [ "$BASE_OK" = 1 ] && break
      echo "  основа: попытка $try не удалась" >&2
      if [ "$MIRROR" != "http://archive.ubuntu.com/ubuntu" ]; then
        MIRROR="http://archive.ubuntu.com/ubuntu"
        echo "  основа: перехожу на $MIRROR" >&2
      fi
    done
  fi
  [ "$BASE_OK" = 1 ] || { echo "не вышло собрать основу системы" >&2; exit 1; }
  touch "$ROOTFS/.debootstrapped"
fi

# --------------------------------------------------------------------------
step "2/6 ядро, киоск, node"
# systemd и его спутники стоят первыми не случайно. debootstrap приносил их
# сам, а готовый архив основы — нет: в нём только apt и dpkg. Без них
# получилась бы система, которой нечем загрузиться, и узнали бы мы об этом
# в самом конце сборки.
#
# Все четыре раздела Ubuntu. main и universe — свободные программы, и одних
# их не хватает: закрытые драйверы сетевых карт лежат в restricted, а
# прошивки, которые нельзя перепаковывать, — в multiverse. Без них часть
# машин остаётся без сети, а «свободный образ» оборачивается неработающим
# ноутбуком.
#
# Отдельной строкой — security. Её здесь не было вовсе, и это значило, что
# система, которая предлагает человеку кнопку «Обновить», не видела ни
# одного исправления безопасности: они выходят именно в этом разделе.
#
# Внутрь образа пишем общедоступное зеркало, а не то, с которого собирали:
# машина сборки могла качать из своего облака, и людям туда ходить незачем.
#
# Здесь — зеркало сборки: с него мы качаем сотни пакетов, и его близость
# решает, уложимся мы в отведённое время или нет. Общедоступное зеркало
# впишется в этот же файл в самом конце, перед сжатием образа.
cat > "$ROOTFS/etc/apt/sources.list" <<EOF
deb $MIRROR $SUITE main universe restricted multiverse
deb $MIRROR $SUITE-updates main universe restricted multiverse
deb $MIRROR $SUITE-security main universe restricted multiverse
EOF

# Готовый архив основы приходит с пустым resolv.conf: debootstrap приносил
# имена серверов от машины сборки, архив — нет. Без них apt в chroot не
# найдёт даже зеркала, и сборка встанет на первом же обращении к сети.
if [ ! -s "$ROOTFS/etc/resolv.conf" ]; then
  cp -L /etc/resolv.conf "$ROOTFS/etc/resolv.conf" 2>/dev/null || true
fi
grep -q '^nameserver' "$ROOTFS/etc/resolv.conf" 2>/dev/null || \
  printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\n' > "$ROOTFS/etc/resolv.conf"
# Сроки для apt на время сборки. Своих у него нет: зависшее соединение с
# зеркалом он ждёт бесконечно. Сборка v11.32 так и простояла два часа на
# шаге 2/6 без единой строки в журнале — apt-get update ждал ответа, а
# оборвал всё общий срок задания. Теперь застрявшее обращение рвётся через
# полминуты и повторяется, а файл убираем перед сжатием: людям он не нужен.
cat > "$ROOTFS/etc/apt/apt.conf.d/80glower-build" <<'APTCONF'
Acquire::http::Timeout "30";
Acquire::https::Timeout "30";
Acquire::Retries "5";
APTCONF
# И запрет запускать службы. Скрипты пакетов (cups, avahi, bluez и другие)
# при установке зовут invoke-rc.d, а в chroot без этого файла он честно
# поднимает настоящий демон. Демон наследует вывод установки, труба не
# закрывается, и сборка молчит до отмены — так стояли v11.32 и v11.33.
# Файл убираем перед сжатием вместе с настройками apt.
printf '#!/bin/sh\nexit 101\n' > "$ROOTFS/usr/sbin/policy-rc.d"
chmod 755 "$ROOTFS/usr/sbin/policy-rc.d"

# Сторож: если шаг затянулся, раз в пять минут показываем, что сейчас
# делают apt и dpkg, — чтобы журнал отвечал, где именно стоим.
( while sleep 300; do
    echo "  … всё ещё идёт установка; сейчас работают:"
    ps -eo etime=,args= | grep -E 'apt|dpkg|postinst|preinst|\.config|frontend|update-' \
      | grep -v grep | cut -c1-160 | head -15 | sed 's/^/    /'
  done ) &
STOROZH=$!

mount --bind /dev "$ROOTFS/dev" 2>/dev/null || true
mount -t proc proc "$ROOTFS/proc" 2>/dev/null || true
mount -t sysfs sys "$ROOTFS/sys" 2>/dev/null || true
cleanup(){ kill "$STOROZH" 2>/dev/null || true; umount -l "$ROOTFS/dev" "$ROOTFS/proc" "$ROOTFS/sys" 2>/dev/null || true; }
trap cleanup EXIT

# Ставим строго то, что перечислено: рекомендации тянут за собой половину
# рабочего стола GNOME. Но у этой строгости есть цена, и однажды она нас
# уже подвела — linux-firmware приходит к ядру именно рекомендацией, а без
# него Wi-Fi-карта остаётся куском кремния: драйвер есть, прошивки к нему
# нет, и система честно говорит, что беспроводных устройств не видно.
# Поэтому прошивки названы явно, первой же строкой после ядра.
#
# Ближе к концу списка идёт то, чего просят чужие программы на Electron и
# Qt. Они часто не объявляют эти зависимости в своих .deb: пакет ставится
# без единой жалобы, а при запуске падает с «cannot open shared object
# file». libopengl0 там не случайно рядом с libgl1: libGL.so.1 лежит в
# libgl1, а libOpenGL.so.0 — совсем в другом пакете, и одно другого не
# заменяет. Именно на нём спотыкался Happ.
#
# Значок в лотке многие программы кладут не сами: они зовут библиотеку
# appindicator, и без неё молча остаются без значка — ни ошибки, ни строчки
# в журнале. Наш приёмник значков при этом работает исправно, просто звать
# его нечем. Поэтому библиотека стоит в образе всегда, а не приходит вместе
# с какой-нибудь одной программой.
#
# libglib2.0-bin даёт gsettings. Им чужие программы прописывают системный
# прокси — VPN-клиенты в режиме прокси делают именно это. Без него команда
# просто не находится, программа молча не может настроить систему, и адрес
# прокси приходится вбивать в каждую программу руками.
#
# grim и slurp снимают экран под Wayland, maim и xclip — под X. Они не
# заменяют друг друга: первые говорят по одному протоколу, вторые по
# другому, и на машине без KMS сеанс идёт под X, где первые бесполезны.
# Кладём обе пары, чтобы «Ножницы» работали на любой машине.
#
# Telegram в образ не кладём, хотя и хотели. В архиве Ubuntu 24.04 пакета
# telegram-desktop больше нет, а оставшиеся пути плохи каждый по-своему:
# сборка с Flathub тянет за собой общую основу и добавляет к образу сотни
# мегабайт, упирая его в предел, который GitHub ставит на файл релиза; а
# архив с сайта не содержит файла значка, и программа осталась бы в меню
# без лица. Поэтому Telegram ставится из магазина одним нажатием — оттуда
# он приходит со значком и обновляется сам.
#
# Там же xwayland, и это не мелочь: без него на нашем рабочем столе не
# запускается вообще ни одна программа для X11, а таких среди сторонних
# приложений большинство. Они честно ищут дисплей, не находят его и
# заканчиваются, ничего не показав. Рядом qtwayland5 и qt6-wayland —
# чтобы программы на Qt умели рисовать напрямую, не через прослойку, — и
# libxcb-cursor0, без которого Qt начиная с 6.5 отказывается запускать
# свой же xcb-путь.
#
# librsvg2-common — не украшение. Значки темы Adwaita лежат в SVG, а GTK
# читает SVG только через этот модуль. Пакет темы лишь «рекомендует» его,
# а рекомендованное мы не ставим, — и без него кнопки всех наших программ
# оставались без значков вовсе.
#
# Ядро — HWE, а не исходное 6.8 из 24.04. Исходное не знает многих
# Wi-Fi-карт последних лет: новых ревизий Realtek 8852BE (8852BE-VT /
# 8852BT), 8851BE, Wi-Fi 7 (Realtek 8922AE, MediaTek MT7925, Intel BE200),
# USB-свистков Realtek 8812AU/8821AU, — и человек видел «беспроводных
# устройств нет» на ноутбуке, где Windows сеть видит. HWE-ядро идёт из того
# же 24.04 и обновляется вместе с ним; прошивки к этим картам уже лежат в
# linux-firmware из noble-updates.
#
# firmware-sof-signed — прошивка звука почти всех ноутбуков Intel последних
# лет. linux-firmware её только «рекомендует», и без явного имени ноутбук
# оставался без звука: карта видна, а играть нечем.
#
# Внутрь самой команды комментарии не ставить: строки склеены обратными
# слешами, и комментарий посреди списка съедает всё, что после него, —
# пакеты молча не попадают в образ, а bash -n такого не замечает.
chroot "$ROOTFS" /bin/bash -e <<'INCHROOT'
export DEBIAN_FRONTEND=noninteractive
# Не молча: если зеркало тянет, это должно быть видно в журнале сразу.
# Три попытки — сеть облака иногда роняет первую.
for try in 1 2 3; do
  timeout 900 apt-get update && break
  echo "  apt-get update: попытка $try не удалась" >&2
  [ "$try" = 3 ] && exit 1
  sleep 15
done
# Вывод не прячем за tail: если что-то встанет, последняя строка журнала
# скажет, на каком пакете. Вход — /dev/null, чтобы скрипт пакета не съел
# остаток этого сценария, и общий срок — сорок минут (обычно хватает пяти).
timeout 2400 apt-get install -y --no-install-recommends -o Dpkg::Progress-Fancy=0 \
  systemd systemd-sysv dbus ca-certificates \
  linux-image-generic-hwe-24.04 live-boot live-boot-initramfs-tools initramfs-tools \
  linux-firmware firmware-sof-signed \
  pciutils usbutils \
  plymouth plymouth-label plymouth-themes \
  labwc wlrctl wlr-randr wtype wlsunset swayidle libseat1 libinput10 libgbm1 libxkbcommon0 foot seatd greetd swaylock i3lock libgl1 libegl1 libgles2 libgl1-mesa-dri mesa-vulkan-drivers \
  wl-clipboard xdg-desktop-portal xdg-desktop-portal-wlr xdg-desktop-portal-gtk \
  thunar gvfs gvfs-fuse mousepad gnome-calculator eog mpv xfce4-terminal \
  udisks2 ntfs-3g exfatprogs dosfstools \
  cryptsetup cryptsetup-initramfs \
  ufw gnome-keyring libpam-gnome-keyring libsecret-1-0 libsecret-tools seahorse \
  fwupd \
  sane-utils sane-airscan simple-scan \
  bluez bluez-tools \
  cups cups-filters cups-browsed cups-pdf avahi-daemon printer-driver-gutenprint \
  locales language-pack-ru language-pack-gnome-ru \
  libgtk-3-0t64 libgtk-layer-shell0 adwaita-icon-theme librsvg2-common \
  xserver-xorg-core xserver-xorg-legacy xserver-xorg-video-vmware xserver-xorg-video-fbdev \
  x11-utils \
  xserver-xorg-video-vesa xserver-xorg-input-libinput xinit x11-xserver-utils \
  sudo \
  fonts-dejavu-core fonts-noto-color-emoji fonts-noto-core fontconfig \
  nodejs curl ca-certificates \
  file less nano \
  libglib2.0-bin \
  apt-utils debconf-utils \
  parted fdisk dosfstools e2fsprogs squashfs-tools \
  flatpak bubblewrap apparmor \
  grub-pc-bin grub-efi-amd64-bin grub2-common efibootmgr \
  network-manager iproute2 alsa-utils pipewire wireplumber pipewire-pulse \
  wpasupplicant iw rfkill wireless-regdb systemd-timesyncd iputils-ping \
  polkitd mate-polkit dbus dbus-daemon \
  brightnessctl xdg-utils libnss3 libatk1.0-0t64 libatk-bridge2.0-0t64 \
  libcups2t64 libdrm2 libxkbcommon0 libxcomposite1 libxdamage1 libxfixes3 \
  libxrandr2 libgbm1 libpango-1.0-0 libcairo2 libasound2t64 \
  libopengl0 libglx0 libglu1-mesa \
  xwayland qtwayland5 qt6-wayland libxcb-cursor0 \
  libayatana-appindicator3-1 gir1.2-ayatanaappindicator3-0.1 \
  grim slurp maim xclip wf-recorder libarchive-tools gvfs-backends ubuntu-drivers-common sound-theme-freedesktop \
  </dev/null 2>&1 | grep -E '^(Setting up|Unpacking|Get:|E:|W:|dpkg)' | cut -c1-120 || true
test -x /usr/bin/labwc || { echo "основные пакеты не установились" >&2; exit 1; }

# Необязательные программы ставим отдельно и поштучно. Причина простая и
# дорого выученная: apt при одном ненайденном имени отменяет установку
# целиком. Стоило добавить в общий список telegram-desktop, которого в
# архиве Ubuntu 24.04 больше нет, — и в образ не попало ничего вообще, а
# сборка развалилась дальше по цепочке, в месте, никак с Telegram не
# связанном. Приятная мелочь не должна ронять систему.
# Обои GNOME — настоящие, из их же пакета: тридцать мегабайт картинок,
# которые человек иначе не получит никак. Набор KDE вдвое тяжелее девяноста
# мегабайт, и класть его в каждый образ — плохая сделка: его предлагают
# доставить одной кнопкой в «Параметрах», уже с машины.
# steam-devices — двадцать килобайт правил udev для геймпадов. Сам Steam
# из песочницы их поставить не может и при первом запуске жалуется окном
# по-английски; человеку, который просто поставил игру, это непонятно.
# clamav — «Защита»: проверка на вирусы по требованию, около 30 МБ. Базу
# в образ не кладём (она в четыре раза больше самого ClamAV): система
# скачает её сама. Службу freshclam гасим ниже — базу обновляет агент.
# dconf и схемы — чтобы чужие программы узнавали тему: без dconf настройки
# GTK живут только в памяти программы, и ключ «тёмная тема» никто не видит.
# qt*-gtk-platformtheme — программам на Qt брать тему из тех же ключей.
# gnome-themes-extra — тёмная Adwaita для чужих программ на GTK3: без неё
# имя Adwaita-dark некуда отдать, и GTK у них откатывался на светлую.
# gamemode и mangohud — игровой режим и счётчик кадров: вместе меньше
# десяти мегабайт, и с ними игры готовы сразу после установки.
for extra in gnome-backgrounds steam-devices clamav clamav-freshclam gamemode mangohud rsync \
             dconf-gsettings-backend gsettings-desktop-schemas qt5-gtk-platformtheme qt6-gtk-platformtheme \
             gnome-themes-extra dmz-cursor-theme bibata-cursor-theme breeze-cursor-theme; do
  apt-get install -y --no-install-recommends "$extra" >/dev/null 2>&1 \
    && echo "  доп.: $extra — поставлен" \
    || echo "  доп.: $extra — в репозитории нет, пропускаю"
done

# Установка рядом с Windows. os-prober находит Windows, и GRUB показывает её
# в меню при включении. Подписанная цепочка (shim → grub → ядро) нужна,
# чтобы GlowerOS грузилась и с включённым Secure Boot: игры с античитом в
# Windows его требуют, и выключать его ради второй системы человек не
# обязан. Пакет shim при установке сам пробует прописать загрузчик; в
# сборке ему прописывать некуда, и если он из-за этого встал криво — убираем
# его, а не оставляем dpkg в полуразобранном виде
for extra in os-prober grub-efi-amd64-signed shim-signed mokutil; do
  apt-get install -y --no-install-recommends "$extra" </dev/null >/dev/null 2>&1 \
    && echo "  загрузка: $extra — поставлен" \
    || echo "  загрузка: $extra — не встал"
done
if [ -n "$(dpkg --audit 2>/dev/null)" ]; then
  dpkg --configure -a >/dev/null 2>&1 || true
  if [ -n "$(dpkg --audit 2>/dev/null)" ]; then
    echo "  загрузка: подписанная цепочка не настроилась — убираю, Secure Boot придётся выключить"
    apt-get purge -y shim-signed grub-efi-amd64-signed >/dev/null 2>&1 || dpkg --purge --force-all shim-signed grub-efi-amd64-signed >/dev/null 2>&1 || true
  fi
fi

# Программы для Windows — через Wine. Самого Wine в образе нет, и это
# вынужденно: с ним образ перерос 2 ГБ, а больше GitHub в выпуск не
# принимает — сборка v11.8 упала ровно на этом. Wine ставит сама система:
# агент доставляет его в фоне через несколько минут после входа, как
# обычную установку, а на машинах постарше он приходит ещё и с обновлением.
#
# Здесь остаётся только разрешение архитектуры i386. Оно ничего не весит,
# а 32-битная половина Wine (на ней почти все setup.exe) без него не
# ставится — так на машине одним шагом меньше.
dpkg --add-architecture i386 || true

# VirtualBox выдаёт себя за видеокарту VMware, но её драйвер под ним не
# работает и сам об этом пишет: «unsupported hypervisor, configuration is
# likely broken». Экран после этого чёрный, и человеку приходится вручную
# выбирать «безопасную графику». Поэтому под VirtualBox драйвер vmwgfx не
# загружаем вовсе — тогда система сразу поднимается через X-сервер. На
# настоящей машине VMware правило не срабатывает и драйвер работает как
# работал.
# Программы из Flathub запускаются в песочнице, а песочнице нужны
# пространства имён пользователя. В Ubuntu 24.04 они по умолчанию закрыты
# для программ без своего профиля AppArmor, и flatpak падает на первом же
# шаге: «ldconfig failed, exit status 256». Для этой системы ограничение
# снимаем — иначе ни одна программа из Flathub не запустится.
cat > /etc/sysctl.d/60-glower-userns.conf <<'SYSCTL'
-kernel.apparmor_restrict_unprivileged_userns=0
-kernel.unprivileged_userns_clone=1
SYSCTL

# Wi-Fi-карты Realtek (rtw88, rtw89 — 8821CE, 8822CE, 8852AE/BE/CE и
# родня) с энергосбережением PCIe то не находят сети, то теряют её через
# минуту: известная беда этих драйверов. Выключаем у них ASPM и глубокий
# сон — на скорость не влияет, батареи берёт чуть больше. Неизвестный
# параметр (у старого ядра) модуль просто пропустит
cat > /etc/modprobe.d/glower-wifi.conf <<'MOD'
options rtw89_pci disable_aspm_l1=y disable_aspm_l1ss=y
options rtw89_core disable_ps_mode=y
options rtw88_pci disable_aspm=y
options rtw88_core disable_lps_deep=y
MOD

# И NetworkManager не усыпляет Wi-Fi: с энергосбережением те же карты
# (и многие другие) роняют связь и медленно отвечают
mkdir -p /etc/NetworkManager/conf.d
cat > /etc/NetworkManager/conf.d/glower-wifi.conf <<'NM'
[connection]
wifi.powersave = 2
NM

cat > /etc/modprobe.d/glower-vmwgfx.conf <<'MOD'
install vmwgfx /bin/sh -c 'grep -qi virtualbox /sys/class/dmi/id/product_name /sys/class/dmi/id/sys_vendor 2>/dev/null || exec modprobe --ignore-install vmwgfx "$@"'
MOD

# initramfs пересобираем: в него должны попасть хуки live-boot и заставка
update-initramfs -u -k all 2>&1 | tail -1
apt-get clean
rm -rf /var/lib/apt/lists/*
INCHROOT

# --------------------------------------------------------------------------
step "3/6 оболочка GlowerOS"
install -d "$ROOTFS/usr/share/glower/ui"
# Агент, знак системы и сценарии. Страниц прежней оболочки (css, js,
# index.html) в системе больше нет: показывать их нечем и незачем —
# рабочий стол и все программы системы теперь свои, без браузерного движка.
for d in agent assets linux; do
  [ -d "$SRC/$d" ] && cp -r "$SRC/$d" "$ROOTFS/usr/share/glower/ui/"
done

# Версия сборки — в саму систему.
#
# До сих пор её там не было вовсе, и на вопрос «какая версия у вас стоит»
# ответить было нечем: в папке с исходниками одна, на машине могла быть
# другая — между ними сборка образа и установка. Мы на этом потеряли не один
# заход: чинили уже починенное и искали давно исправленное.
#
# Берём метку из самого дерева. Если git недоступен (собирают из архива),
# пишем хотя бы день сборки — это лучше, чем ничего.
RELEASE=$(git -C "$SRC/.." describe --tags --always --dirty 2>/dev/null \
          || sed -n 's/^ *"version": *"\([^"]*\)".*/\1/p' "$SRC/package.json" | head -n1)
[ -n "$RELEASE" ] || RELEASE=$(date -u +%Y-%m-%d)
printf '%s\n' "$RELEASE" > "$ROOTFS/etc/glower-release"
echo "  версия сборки: $RELEASE"
install -m 755 "$SRC/linux/glower-session" "$ROOTFS/usr/bin/glower-session"
# установка на диск: сценарий лежит в системе и вызывается оболочкой через sudo
install -m 755 "$SRC/linux/glower-install" "$ROOTFS/usr/bin/glower-install"
install -m 755 "$SRC/linux/glower-fix" "$ROOTFS/usr/bin/glower-fix"
# Спасательный ключ: меню спасения до экрана входа, если вставлен ключ.
# Включена ссылкой из пакета (multi-user.target.wants), а не systemctl
# enable: так она включится и на машинах, что получат её обновлением
install -m 755 "$SRC/linux/glower-rescue" "$ROOTFS/usr/bin/glower-rescue"
install -D -m 644 "$SRC/linux/apt-80glower-net" "$ROOTFS/etc/apt/apt.conf.d/80glower-net"
install -D -m 644 "$SRC/linux/modprobe-glower-wl.conf" "$ROOTFS/etc/modprobe.d/glower-wl.conf"
install -m 755 "$SRC/linux/glower-wifi-antenna" "$ROOTFS/usr/bin/glower-wifi-antenna"
# Wi-Fi без энергосбережения: страховка к настройке NetworkManager —
# при каждом подключении сценарий сам выключает сон карты
install -D -m 755 "$SRC/linux/glower-wifi-powersave" "$ROOTFS/etc/NetworkManager/dispatcher.d/90-glower-wifi-powersave"
# Сон: кому нельзя будить машину (agent/sleep.mjs находит, кто будит её
# сразу после засыпания) — и хук, который перед сном применяет запреты
install -m 755 "$SRC/linux/glower-sleep" "$ROOTFS/usr/bin/glower-sleep"
install -D -m 755 "$SRC/linux/glower-sleep-hook" "$ROOTFS/usr/lib/systemd/system-sleep/glower-sleep"
# Игры: настройки ядра как в SteamOS, ntsync для Wine/Proton, glthread для
# Minecraft (см. комментарии в самих файлах). Приоритет игре и полную
# частоту встройке настраивает агент (agent/games.mjs, ~/.config/gamemode.ini)
install -D -m 644 "$SRC/linux/sysctl-80-glower-perf.conf" "$ROOTFS/usr/lib/sysctl.d/80-glower-perf.conf"
install -D -m 644 "$SRC/linux/modules-glower-ntsync.conf" "$ROOTFS/usr/lib/modules-load.d/glower-ntsync.conf"
install -D -m 644 "$SRC/linux/udev-70-glower-ntsync.rules" "$ROOTFS/usr/lib/udev/rules.d/70-glower-ntsync.rules"
install -D -m 644 "$SRC/linux/drirc-glower-games.conf" "$ROOTFS/usr/share/drirc.d/50-glower-games.conf"
install -D -m 644 "$SRC/linux/udev-80-glower-wifi-antenna.rules" "$ROOTFS/usr/lib/udev/rules.d/80-glower-wifi-antenna.rules"
# Заставка загрузки — до самого экрана входа (см. комментарий в файле)
install -D -m 644 "$SRC/linux/plymouth-retain.conf" "$ROOTFS/usr/lib/systemd/system/plymouth-quit.service.d/glower-retain.conf"
rm -f "$ROOTFS/usr/lib/systemd/system/greetd.service.d/glower-plymouth.conf"
install -D -m 644 "$SRC/linux/glower-rescue.service" "$ROOTFS/usr/lib/systemd/system/glower-rescue.service"
install -d "$ROOTFS/usr/lib/systemd/system/multi-user.target.wants"
ln -sf ../glower-rescue.service "$ROOTFS/usr/lib/systemd/system/multi-user.target.wants/glower-rescue.service"
# пробный режим с флешки: Esc в установщике снимает маски быстрой загрузки
install -m 755 "$SRC/linux/glower-try" "$ROOTFS/usr/bin/glower-try"
# Ярлыки своих программ с типами файлов: по ним Блокнот, Фото, Paint и
# Музыка видны в «Открыть с помощью» — и у нас, и у чужих программ (Firefox,
# открывая скачанное, спрашивает систему). И они же — программы по
# умолчанию в сеансе GlowerOS (gloweros-/labwc-mimeapps.list)
install -d "$ROOTFS/usr/share/applications"
install -m 644 "$SRC"/linux/applications/*.desktop "$SRC"/linux/applications/*-mimeapps.list "$ROOTFS/usr/share/applications/"
install -D -m 755 "$SRC/linux/glower-fast-generator" "$ROOTFS/usr/lib/systemd/system-generators/glower-fast"
# кнопки окна у всех программ GTK, Firefox тоже: свернуть, развернуть, закрыть
install -m 644 "$SRC/linux/90_glower.gschema.override" "$ROOTFS/usr/share/glib-2.0/schemas/90_glower.gschema.override"
chroot "$ROOTFS" glib-compile-schemas /usr/share/glib-2.0/schemas >/dev/null 2>&1 || true
# открыть скачанный файл-установщик: передаёт его оболочке, а та спрашивает
install -m 755 "$SRC/linux/glower-open-package" "$ROOTFS/usr/bin/glower-open-package"
# Посредник для снимков экрана: его зовёт оконный сервер по сочетанию клавиш
install -m 755 "$SRC/linux/glower-shot" "$ROOTFS/usr/bin/glower-shot"
install -m 755 "$SRC/linux/glower-clip-note" "$ROOTFS/usr/bin/glower-clip-note"
# Такой же посредник для клавиши Win: она открывает меню программ. Клавиши
# достаются окну в фокусе, поэтому Win держит оконный сервер, а не страница
install -m 755 "$SRC/linux/glower-menu" "$ROOTFS/usr/bin/glower-menu"
# И такой же — для рабочих столов: Win с Page Up/Down, как в GNOME
install -m 755 "$SRC/linux/glower-desk" "$ROOTFS/usr/bin/glower-desk"
install -m 755 "$SRC/linux/glower-exe" "$ROOTFS/usr/bin/glower-exe"
install -m 755 "$SRC/linux/glower-admin" "$ROOTFS/usr/bin/glower-admin"
# Пароль на замке (glower-lock) проверяет PAM своей службой — той же
# проверкой, что и вход в систему
install -d "$ROOTFS/etc/pam.d"
install -m 644 "$SRC/linux/pam-glower-lock" "$ROOTFS/etc/pam.d/glower-lock"
# Рабочий стол — своя программа на Rust, без браузерного движка (panel/).
# Её собирает шаг до образа в .github/workflows/build-iso.yml: внутри chroot
# Rust не нужен. Собираем и здесь, если её ещё нет, а cargo под рукой. Без
# неё рабочего стола нет вовсе — тогда сборка останавливается.
PANEL_BIN="$SRC/panel/target/release/glower-panel"
if [ ! -x "$PANEL_BIN" ] && command -v cargo >/dev/null 2>&1; then
  (cd "$SRC/panel" && cargo build --release --locked) || true
fi
if [ -x "$PANEL_BIN" ]; then
  install -m 755 "$PANEL_BIN" "$ROOTFS/usr/bin/glower-panel"
  # Та же программа под другими именами: экран блокировки и экран входа
  ln -sf glower-panel "$ROOTFS/usr/bin/glower-lock"
  ln -sf glower-panel "$ROOTFS/usr/bin/glower-login"
  # …и программы системы, переписанные на Rust
  ln -sf glower-panel "$ROOTFS/usr/bin/glower-notepad"
  ln -sf glower-panel "$ROOTFS/usr/bin/glower-calc"
  ln -sf glower-panel "$ROOTFS/usr/bin/glower-files"
  ln -sf glower-panel "$ROOTFS/usr/bin/glower-settings"
  ln -sf glower-panel "$ROOTFS/usr/bin/glower-store"
  for prog in glower-taskmgr glower-photos glower-snip glower-installer glower-music glower-paint glower-calendar glower-clock glower-todo glower-props glower-scan glower-run glower-control glower-splash glower-hang; do ln -sf glower-panel "$ROOTFS/usr/bin/$prog"; done
  echo "  рабочий стол: $(du -k "$PANEL_BIN" | cut -f1) КБ"
else
  echo "нет panel/target/release/glower-panel — рабочий стол собрать не из чего"
  exit 1
fi
# Свой оконный сервер (wm/, glower-wm) — пока по выбору в «Параметрах»,
# основным остаётся labwc. Его тоже собирает шаг до образа. Нет его — не
# беда: сеанс просто идёт под labwc, поэтому сборку это не останавливает.
WM_BIN="$SRC/wm/target/release/glower-wm"
if [ ! -x "$WM_BIN" ] && command -v cargo >/dev/null 2>&1; then
  (cd "$SRC/wm" && cargo build --release --locked) || true
fi
if [ -x "$WM_BIN" ]; then
  install -m 755 "$WM_BIN" "$ROOTFS/usr/bin/glower-wm"
  echo "  оконный сервер: $(du -k "$WM_BIN" | cut -f1) КБ"
else
  echo "  оконный сервер glower-wm не собран — будет только labwc"
fi
# Приёмник значков лотка. Разговор с шиной разобран в нём руками, поэтому
# ничего, кроме самого Python, ему не нужно — ни python3-dbus, ни python3-gi.
install -m 755 "$SRC/linux/glower-tray" "$ROOTFS/usr/bin/glower-tray"
# экран входа: та же оболочка, но до всякого рабочего стола
install -m 755 "$SRC/linux/glower-greeter" "$ROOTFS/usr/bin/glower-greeter"
# «врач» — одно слово вместо простыни из curl и systemd-analyze. Человек
# диагностику набирает руками, глядя в телефон; длинную команду он не
# наберёт без опечаток, а короткую наберёт.
install -m 755 "$SRC/linux/врач" "$ROOTFS/usr/bin/врач"
# Те же два слова латиницей. Русское слово набирается только в русской
# раскладке, а она не всегда включена — у нас уже приходили сообщения,
# набранные русскими словами в латинской раскладке. «dhfx» — это ровно
# то, что получается, если набрать «врач», забыв переключиться.
ln -sf врач "$ROOTFS/usr/bin/vrach"
ln -sf врач "$ROOTFS/usr/bin/dhfx"
# Настройки терминала: главное там — Ctrl+V вставляет, как везде.
#
# Кладём к себе, а не в /etc/xdg/foot: этот путь занят пакетом foot, и файл
# в нём принадлежит ему. Наш пакет не может владеть чужим файлом — dpkg
# откажется его ставить, и обновление системы встанет на ровном месте.
# Свой каталог сеанс подставляет первым в XDG_CONFIG_DIRS, и foot берёт
# наши настройки, не трогая чужих.
install -d "$ROOTFS/usr/share/glower/xdg/foot"
install -m 644 "$SRC/linux/foot.ini" "$ROOTFS/usr/share/glower/xdg/foot/foot.ini"
# настройки оконного сервера: оболочка внизу стопки, чужие окна — поверх неё
install -d "$ROOTFS/usr/share/glower/labwc"
install -m 644 "$SRC/linux/labwc/rc.xml" "$ROOTFS/usr/share/glower/labwc/rc.xml"
# Экрану входа — своя настройка: там оболочка обычное окно с фокусом,
# а не фон рабочего стола, который клавиатуры не получает.
install -d "$ROOTFS/usr/share/glower/labwc-вход"
install -m 644 "$SRC/linux/labwc-вход/rc.xml" "$ROOTFS/usr/share/glower/labwc-вход/rc.xml"

# --------------------------------------------------------------------------
# Браузер.
#
# В Ubuntu 24.04 пакеты firefox и chromium — пустышки, ведущие к snap: внутрь
# образа они не годятся. Поэтому берём Firefox из официального хранилища
# Mozilla: свободная лицензия, распространять можно, есть русский язык.
#
# Закрытые сборки Google в образ не кладём: раздавать чужой закрытый продукт
# без их согласия нельзя. Кому нужен именно Chrome — поставит его из Магазина
# программ, и скачает его тогда своя машина, а не мы.
# --------------------------------------------------------------------------
# Опрос чужих окон.
#
# Панель задач должна знать, что происходит с окнами других программ:
# развёрнуто ли окно, в работе ли оно, не занимает ли весь экран. wlrctl на
# это отвечает неверно — развёрнутое окно он называет неразвёрнутым, —
# поэтому спрашиваем оконный сервер сами маленькой своей программой.
#
# Средства сборки нужны только здесь и сразу убираются: в готовом образе
# остаётся один небольшой исполняемый файл.
# X-сервер должен запускаться от имени человека, а не только от root: на
# машинах без управления видеокартой это единственный способ показать
# рабочий стол. Без этой настройки Xorg молча отказывается стартовать, и
# человек видит чёрный экран.
cat > "$ROOTFS/etc/X11/Xwrapper.config" <<'XWRAP'
allowed_users=anybody
needs_root_rights=yes
XWRAP

# --------------------------------------------------------------------------
# Заставка загрузки.
#
# Раньше при включении по экрану бежали сообщения служб — так выглядит
# сервер, а не система для человека. Теперь их место занимает своя заставка:
# логотип и точки, по которым видно, что система жива. Сообщения никуда не
# делись — они под пунктом меню «с сообщениями системы».
step "3.3/6 заставка загрузки"
install -d "$ROOTFS/usr/share/plymouth/themes/glower"
install -m 644 "$SRC/linux/plymouth/glower.plymouth" "$ROOTFS/usr/share/plymouth/themes/glower/"
install -m 644 "$SRC/linux/plymouth/glower.script"   "$ROOTFS/usr/share/plymouth/themes/glower/"
# Все картинки темы разом: добавленная картинка не должна теряться оттого,
# что её забыли вписать сюда руками (курсор dot.png и прочие). Пустой
# шаблон пропускаем: иначе install получил бы саму строку «*.png» и
# остановил сборку.
for img in "$SRC"/linux/plymouth/*.png; do
  [ -e "$img" ] || continue
  install -m 644 "$img" "$ROOTFS/usr/share/plymouth/themes/glower/"
done
# Заставка всегда на тёмном — знак с подсвеченными кольцами
install -m 644 "$SRC/assets/logo-dark.png"           "$ROOTFS/usr/share/plymouth/themes/glower/logo.png"
install -m 644 "$SRC/assets/logo-word.png"           "$ROOTFS/usr/share/plymouth/themes/glower/word.png"
# Знак системы — и как значок «glower» в теме значков: им пользуются окна
# «О программе» чужих программ и всё, что ищет логотип дистрибутива
for n in 64 256 512; do
  f="$SRC/assets/logo-$n.png"; [ "$n" = 512 ] && f="$SRC/assets/logo.png"
  install -D -m 644 "$f" "$ROOTFS/usr/share/icons/hicolor/${n}x${n}/apps/glower.png"
  install -D -m 644 "$f" "$ROOTFS/usr/share/icons/hicolor/${n}x${n}/apps/distributor-logo.png"
done
install -D -m 644 "$SRC/assets/logo-256.png" "$ROOTFS/usr/share/pixmaps/glower.png"
chroot "$ROOTFS" /bin/bash -e <<'INPLY'
export DEBIAN_FRONTEND=noninteractive
gtk-update-icon-cache -q -f /usr/share/icons/hicolor 2>/dev/null || true
# Тема заставки выбирается через альтернативы: отдельной программы для этого
# в Ubuntu нет, а ссылка default.plymouth и есть выбор системы.
update-alternatives --install /usr/share/plymouth/themes/default.plymouth \
  default.plymouth /usr/share/plymouth/themes/glower/glower.plymouth 200 >/dev/null 2>&1 || true
update-alternatives --set default.plymouth \
  /usr/share/plymouth/themes/glower/glower.plymouth >/dev/null 2>&1 || true
# Заставка живёт в initramfs — без пересборки её не будет видно
update-initramfs -u -k all 2>&1 | tail -1
INPLY
if chroot "$ROOTFS" readlink -f /usr/share/plymouth/themes/default.plymouth 2>/dev/null | grep -q glower; then
  echo "  заставка: своя"
else
  echo "  ВНИМАНИЕ: заставка не выбрана — загрузка будет с сообщениями"
fi

step "3.4/6 опрос чужих окон"
install -d "$ROOTFS/tmp/toplevels"
cp "$SRC/linux/toplevels/glower-toplevels.c" "$ROOTFS/tmp/toplevels/"
cp "$SRC/linux/toplevels/wlr-foreign-toplevel-management-unstable-v1.xml" "$ROOTFS/tmp/toplevels/"
chroot "$ROOTFS" /bin/bash -e <<'INTOP'
export DEBIAN_FRONTEND=noninteractive
# Списки пакетов на этом шаге уже вычищены — читаем их заново
apt-get update -qq
apt-get install -y --no-install-recommends gcc libc6-dev libwayland-dev libwayland-bin 2>&1 | tail -1
cd /tmp/toplevels
wayland-scanner client-header wlr-foreign-toplevel-management-unstable-v1.xml ft.h
wayland-scanner private-code  wlr-foreign-toplevel-management-unstable-v1.xml ft.c
gcc -O2 -o /usr/bin/glower-toplevels glower-toplevels.c ft.c -lwayland-client
chmod 755 /usr/bin/glower-toplevels
apt-get purge -y gcc libc6-dev libwayland-dev libwayland-bin 2>&1 | tail -1
apt-get autoremove -y 2>&1 | tail -1
rm -rf /tmp/toplevels /var/lib/apt/lists/*
INTOP
chroot "$ROOTFS" test -x /usr/bin/glower-toplevels \
  || { echo "  ОШИБКА: опрос чужих окон не собрался"; exit 1; }
echo "  готово: /usr/bin/glower-toplevels"

step "3.5/6 браузер"
chroot "$ROOTFS" /bin/bash -e <<'INBROWSER'
export DEBIAN_FRONTEND=noninteractive
install -d -m 0755 /etc/apt/keyrings
if curl -fsSL https://packages.mozilla.org/apt/repo-signing-key.gpg -o /etc/apt/keyrings/packages.mozilla.org.asc; then
  echo 'deb [signed-by=/etc/apt/keyrings/packages.mozilla.org.asc] https://packages.mozilla.org/apt mozilla main' \
    > /etc/apt/sources.list.d/mozilla.list
  # Пустышка Ubuntu не должна побеждать настоящий пакет Mozilla
  cat > /etc/apt/preferences.d/mozilla <<'PIN'
Package: *
Pin: origin packages.mozilla.org
Pin-Priority: 1000
PIN
  apt-get update -qq
  apt-get install -y --no-install-recommends firefox 2>&1 | tail -1
  apt-get install -y --no-install-recommends firefox-l10n-ru 2>&1 | tail -1 || true
else
  echo "  хранилище Mozilla недоступно"
fi

# Firefox мог не поставиться: нет сети до Mozilla, отказ хранилища. Тогда
# браузера в образе нет — «Браузер» в доке откроет Магазин на Firefox, и
# машина скачает его сама, как только появится сеть.
if [ -x /usr/bin/firefox ]; then echo "  браузер: Firefox"
else echo "  ВНИМАНИЕ: браузер в образ не попал — его предложит Магазин"; fi
INBROWSER


# --------------------------------------------------------------------------
# Чем открывать: ссылки, картинки, тексты, музыку и папки.
#
# Без этого нажатая в чужом окне ссылка не откроется нигде, и для человека
# это выглядит как «ссылки не работают».
install -d "$ROOTFS/usr/share/applications"

# Скачанный .deb должен ставиться двойным щелчком, как в любой системе.
cat > "$ROOTFS/usr/share/applications/glower-package.desktop" <<'PKG'
[Desktop Entry]
Type=Application
Name=Установка программы
Name[en]=Install package
Comment=Поставить программу из скачанного файла
Exec=/usr/bin/glower-open-package %f
Icon=system-software-install
Terminal=false
NoDisplay=true
MimeType=application/vnd.debian.binary-package;application/x-deb;application/vnd.flatpak.ref;application/vnd.appimage;application/x-iso9660-appimage;
PKG

# Программы Windows открываются двойным щелчком — через Wine.
# Типов у .exe несколько: базы типов разных лет зовут его по-разному, и
# отозваться нужно на все имена, иначе щелчок уйдёт в текстовый редактор.
cat > "$ROOTFS/usr/share/applications/glower-exe.desktop" <<'EXE'
[Desktop Entry]
Type=Application
Name=Программа Windows
Name[en]=Windows program
Comment=Запустить программу для Windows
Exec=/usr/bin/glower-exe %f
Icon=wine
Terminal=false
NoDisplay=true
MimeType=application/x-ms-dos-executable;application/x-msdownload;application/vnd.microsoft.portable-executable;application/x-ms-ne-executable;application/x-msi;application/x-ms-shortcut;
EXE

# Ссылки отдаём тому браузеру, который на самом деле лежит в образе.
BROWSER_DESKTOP=""
for cand in firefox.desktop; do
  if [ -f "$ROOTFS/usr/share/applications/$cand" ]; then BROWSER_DESKTOP="$cand"; break; fi
done
[ -n "$BROWSER_DESKTOP" ] || BROWSER_DESKTOP=firefox.desktop
echo "  ссылки открывает: $BROWSER_DESKTOP"
cat > "$ROOTFS/usr/share/applications/mimeapps.list" <<MIME
[Default Applications]
x-scheme-handler/http=$BROWSER_DESKTOP
x-scheme-handler/https=$BROWSER_DESKTOP
x-scheme-handler/about=$BROWSER_DESKTOP
x-scheme-handler/unknown=$BROWSER_DESKTOP
text/html=$BROWSER_DESKTOP
text/plain=glower-notepad.desktop
inode/directory=glower-files.desktop
image/png=glower-photos.desktop
image/jpeg=glower-photos.desktop
image/gif=glower-photos.desktop
image/webp=glower-photos.desktop
image/svg+xml=glower-photos.desktop
audio/mpeg=glower-music.desktop
audio/flac=glower-music.desktop
audio/ogg=glower-music.desktop
video/mp4=mpv.desktop
video/x-matroska=mpv.desktop
video/webm=mpv.desktop
application/pdf=$BROWSER_DESKTOP
application/vnd.debian.binary-package=glower-package.desktop
application/x-deb=glower-package.desktop
application/vnd.flatpak.ref=glower-package.desktop
application/vnd.appimage=glower-package.desktop
application/x-iso9660-appimage=glower-package.desktop
application/x-ms-dos-executable=glower-exe.desktop
application/x-msdownload=glower-exe.desktop
application/vnd.microsoft.portable-executable=glower-exe.desktop
application/x-ms-ne-executable=glower-exe.desktop
application/x-msi=glower-exe.desktop
application/x-ms-shortcut=glower-exe.desktop
MIME
chroot "$ROOTFS" update-desktop-database /usr/share/applications >/dev/null 2>&1 || true

# --------------------------------------------------------------------------
step "4/6 автозапуск сеанса"
chroot "$ROOTFS" /bin/bash -e <<'INCHROOT'
id glower >/dev/null 2>&1 || useradd -m -s /bin/bash glower
# Группы задаём отдельно: при повторной сборке пользователь уже есть, и
# строка выше не выполняется — а группы всё равно должны быть на месте.
usermod -aG video,audio,input,render,tty,adm,systemd-journal,lpadmin,lp glower
passwd -d glower
# как в любой живой системе: разбор на месте без пароля
usermod -aG sudo glower 2>/dev/null || true
# Игровой режим поднимает приоритет игры только тем, кто в группе gamemode
usermod -aG gamemode glower 2>/dev/null || true
echo 'glower ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/glower
chmod 440 /etc/sudoers.d/glower
# Ubuntu настраивает NetworkManager так, что он ведёт только Wi-Fi и модемы,
# а проводную сеть оставляет netplan и systemd-networkd, которых в нашей
# системе нет. В итоге кабель есть, а DHCP никто не запрашивает — машина без
# сети. Возвращаем NetworkManager всё железо и просим его самого писать
# адреса DNS: systemd-resolved в образ не входит.
mkdir -p /etc/NetworkManager/conf.d
cat > /etc/NetworkManager/conf.d/10-glower.conf <<'NMCONF'
[keyfile]
unmanaged-devices=none

[main]
dns=default
rc-manager=file
NMCONF

# Flathub: главный источник программ, которых нет в репозиториях Ubuntu —
# Telegram, Firefox, Spotify и прочие. Подключаем сразу, чтобы человеку не
# пришлось об этом знать.
flatpak remote-add --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo 2>/dev/null || true
# Списки Flathub кладём сразу: иначе первый поиск в собранной системе честно
# ничего не найдёт, и человеку придётся догадываться, что источник не готов.
# Если у машины сборки нет сети — не беда, система подключит их сама.
flatpak update --appstream -y --noninteractive 2>/dev/null || true

# Язык системы. Без него настоящие программы говорят по-английски, и
# человек, ради которого всё затевалось, упирается в чужой язык на первом же
# окне. Русский ставим языком по умолчанию, английский остаётся запасным.
sed -i 's/^# *\(ru_RU.UTF-8\)/\1/; s/^# *\(en_US.UTF-8\)/\1/' /etc/locale.gen 2>/dev/null || true
printf 'ru_RU.UTF-8 UTF-8\nen_US.UTF-8 UTF-8\n' >> /etc/locale.gen
locale-gen ru_RU.UTF-8 en_US.UTF-8 >/dev/null 2>&1 || true
cat > /etc/default/locale <<'LOC'
LANG=ru_RU.UTF-8
LANGUAGE=ru:en
LC_ALL=ru_RU.UTF-8
LOC
cat > /etc/locale.conf <<'LOC'
LANG=ru_RU.UTF-8
LANGUAGE=ru:en
LOC

echo "GlowerOS" > /etc/hostname
# файл достался от машины, где собирали образ: адреса чужие, пусть его
# заполняет NetworkManager по настоящему подключению
# Строку ниже NetworkManager перепишет своими адресами, как только появится
# настоящее подключение. Публичный адрес оставлен на случай, если сеть есть,
# а своих адресов DHCP не выдал.
printf '# этот файл заполняет NetworkManager\nnameserver 8.8.8.8\n' > /etc/resolv.conf
printf '127.0.0.1\tlocalhost\n127.0.1.1\tGlowerOS\n' > /etc/hosts
# --------------------------------------------------------------------------
# Драйверы сетевых карт, которых нет в ядре.
#
# Большинство карт ядро знает само, а прошивки к ним лежат в linux-firmware —
# он уже стоит. Но есть карты, драйверы к которым в ядро не входят: их
# держат отдельно, потому что они закрытые или просто не приняты. Такая
# карта выглядит для системы как отсутствующая, и человек читает
# «беспроводных устройств нет», глядя на живую железку.
#
# Ставим их по одному и не считаем неудачу поводом остановить сборку: эти
# драйверы собираются под конкретное ядро, и если какой-то из них однажды
# перестанет собираться, образ всё равно нужен — на других картах он не
# нужен вовсе. Заголовки ядра оставляем в системе намеренно: после
# обновления ядра драйверы должны пересобраться сами, иначе Wi-Fi отвалится
# ровно в тот день, когда человек нажмёт «Обновить».
# Списки пакетов здесь могут оказаться пустыми — их чистят выше после
# сборки glower-toplevels, — и тогда заголовки с драйверами молча не встали бы
apt-get update -qq || true
apt-get install -y --no-install-recommends linux-headers-generic-hwe-24.04 dkms || true

# Broadcom. BCM43142 и родня — единственные карты, к которым не подходит
# ни один открытый драйвер. При этом Bluetooth в той же железке работает
# через общий драйвер, и со стороны кажется, что Wi-Fi-карты нет вовсе.
# Стоит в множестве ноутбуков Lenovo и HP тех лет.
#
# Realtek 8821CE, 8812AU, 88x2BU отдельных драйверов больше не просят:
# HWE-ядро знает их само (rtw88), а прежние пакеты rtl*-dkms в 24.04 и не
# существовали — сборка молча их пропускала.
#
# Broadcom b43. Старые карты, где сам драйвер в ядре есть, а прошивку
# нельзя распространять: пакет выкачивает её у производителя и режет на
# части сам. Здесь, при сборке, сеть есть — значит, прошивка ляжет в образ,
# и на машине человека она уже будет.
# Bluetooth. Прошивки к части адаптеров лежат отдельно от linux-firmware —
# без них железка видна ядру, но хода ей нет, и человек читает «адаптера
# нет», глядя на живую машину. Пакет маленький, ставится всегда.
# lsusb для опознания адаптера у нас уже есть — usbutils стоит выше.
# Не собравшийся драйвер убираем сразу: недонастроенный пакет оставил бы
# dpkg в поломанном состоянии, и следующие apt-get падали бы один за другим
for drv in bluez-firmware \
               bcmwl-kernel-source \
               firmware-b43-installer \
               firmware-b43legacy-installer; do
  if apt-get install -y --no-install-recommends "$drv" >/dev/null 2>&1; then
    echo "  драйвер $drv: встал"
  else
    echo "  драйвер $drv: не поставился — карты этого вида останутся без сети"
    apt-get purge -y "$drv" >/dev/null 2>&1 || dpkg --remove --force-remove-reinstreq "$drv" >/dev/null 2>&1 || true
  fi
done

# Модемы и телефон вместо модема. Сюда попадают USB-свистки операторов,
# встроенные модемы ноутбуков и обычный телефон, раздающий интернет по
# кабелю: NetworkManager умеет с ними работать, но только если рядом есть
# ModemManager и переключатель режимов — иначе свисток так и останется
# виртуальным приводом с драйверами для Windows.
apt-get install -y --no-install-recommends \
  modemmanager usb-modeswitch usb-modeswitch-data libmbim-utils libqmi-utils || \
  echo "  поддержка модемов не встала"

INCHROOT

cat > "$ROOTFS/etc/systemd/system/glower.service" <<'UNIT'
[Unit]
Description=Сеанс GlowerOS
# Три неудачи за две минуты — и systemd останавливается: на экране остаётся
# объяснение, а не бесконечный круг перезапусков.
StartLimitBurst=3
StartLimitIntervalSec=120
After=systemd-user-sessions.service seatd.service getty@tty1.service
Wants=seatd.service
# За первую консоль нельзя бороться вдвоём: если getty успевает раньше,
# он забирает tty1, а сеанс получает SIGHUP и умирает — снаружи это
# выглядит как «система показала обычный текстовый вход».
Conflicts=getty@tty1.service

[Service]
User=glower
PAMName=login
TTYPath=/dev/tty1
TTYReset=yes
TTYVHangup=yes
StandardInput=tty-force
StandardOutput=journal
# Сеансу не нужны особые права ядра. Одно такое право (cap_wake_alarm)
# доставалось ему по наследству, и из-за него отказывалась работать песочница
# flatpak: она отказывается запускаться, если у позвавшего есть права, но он
# не setuid. Снимаем их явно — программы от этого ничего не теряют.
AmbientCapabilities=
CapabilityBoundingSet=~CAP_WAKE_ALARM
Environment=XDG_RUNTIME_DIR=/run/user/1000
Environment=XDG_SESSION_TYPE=wayland
Environment=LANG=ru_RU.UTF-8
Environment=LANGUAGE=ru:en
Environment=LC_ALL=ru_RU.UTF-8
# Кавычки обязательны: без них systemd видит только первое слово, а
# остальные ключи молча теряет — оттого в системе не работали ни выключение,
# ни установка, ни сети.
Environment="GLOWER_FLAGS=--system --allow-open --allow-launch --allow-power --allow-install --allow-net --allow-packages"
ExecStartPre=/bin/mkdir -p /run/user/1000
ExecStartPre=/bin/chown glower:glower /run/user/1000
# Песочнице flatpak нужны пространства имён пользователя. Файл в /etc/sysctl.d
# делает то же самое при загрузке, но полагаться на один путь не будем:
# знак «+» означает, что строка выполняется с правами root.
ExecStartPre=+/bin/sh -c '/sbin/sysctl -q -w kernel.apparmor_restrict_unprivileged_userns=0 2>/dev/null || true'
# Оконный сервер выбирает сам сеанс: labwc прямо на видеокарте, а где её
# ядро не берёт — тот же labwc внутри X-сервера.
ExecStart=/usr/bin/glower-session
# Три неудачи подряд — и systemd останавливается: на экране остаётся
# объяснение, а не мигающий курсор.
Restart=on-failure
RestartSec=3
[Install]
WantedBy=multi-user.target
UNIT

# Пакеты, установленные в chroot, свои службы не включают: политика chroot
# это запрещает. Поэтому всё, без чего система не живёт, включаем руками.
# Особенно dbus: без него не стартует NetworkManager, и машина остаётся
# вообще без сети — ни провода, ни Wi-Fi.
chroot "$ROOTFS" /bin/sh -c '
  for unit in dbus.socket dbus.service polkit.service NetworkManager.service \
              wpa_supplicant.service systemd-timesyncd.service \
              cups.service cups-browsed.service avahi-daemon.service \
              bluetooth.service udisks2.service; do
    systemctl enable "$unit" >/dev/null 2>&1 || true
  done' || true

# --------------------------------------------------------------------------
# Вход в систему.
#
# Кто сидит за машиной, решает служба входа greetd: она спрашивает пароль у
# самой системы через PAM и заводит настоящий сеанс. Экран входа рисует наша
# же оболочка — вид у системы один и тот же и до входа, и после.
#
# На живом носителе входить некому и незачем: пароля там ни у кого нет,
# поэтому первый сеанс запускается сам. На установленной системе этот кусок
# убирает установщик, если человек задал пароль.
install -d "$ROOTFS/etc/greetd"
cat > "$ROOTFS/etc/greetd/config.toml" <<'GREETD'
[terminal]
vt = 1

[default_session]
command = "/usr/bin/glower-greeter"
user = "_greetd"

[initial_session]
command = "/usr/bin/glower-session"
user = "glower"
GREETD

chroot "$ROOTFS" /bin/sh -c '
  id _greetd >/dev/null 2>&1 || useradd -r -M -s /usr/sbin/nologin _greetd
  usermod -aG video,input,tty,seat _greetd 2>/dev/null || \
    usermod -aG video,input,tty _greetd 2>/dev/null || true
' || true

# Сеанс запускает служба входа, а не он сам: иначе они спорили бы за экран
# --------------------------------------------------------------------------
# Стена и хранилище паролей.
#
# Стена включена сразу и по умолчанию не пускает никого внутрь, а наружу
# пускает всё. Дома за роутером она почти не нужна — но та же машина
# оказывается в кафе и в аэропорту, а там в неё стучатся все подряд.
# Открытым оставлен только mDNS: им система находит принтеры в сети, и без
# него печать по сети перестала бы работать молча.
chroot "$ROOTFS" /bin/sh -c '
  ufw default deny incoming  >/dev/null 2>&1 || true
  ufw default allow outgoing >/dev/null 2>&1 || true
  ufw allow 5353/udp         >/dev/null 2>&1 || true
  ufw --force enable         >/dev/null 2>&1 || true
' || true
chroot "$ROOTFS" systemctl enable ufw.service >/dev/null 2>&1 || true

# Служба прошивок и опрос сканеров по сети. Вторая нужна для нынешних
# «всё в одном»: они показывают себя не по кабелю, а по сети, тем же
# способом, каким находятся принтеры.
#
# Чего не поднимаем при загрузке.
#
# Замер на живой машине (Lenovo B590): ядро 5,5 с, пользовательская часть
# 25,5 с. Из них:
#
#     9,2 с  fwupd.service                  прошивки
#     7,1 с  NetworkManager.service         сеть
#     6,4 с  NetworkManager-wait-online     ждёт, пока сеть поднимется
#     5,6 с  e2scrub_reap.service           уборка за проверкой разделов LVM
#     3,8 с  accounts-daemon.service        список учётных записей для GDM
#
# Службу прошивок я сам же и поднимал при загрузке — рассудив, что полминуты
# в фоне лучше, чем полминуты ожидания, когда человек откроет «Обновления».
# Замер этот размен опроверг: прошивки смотрят раз в полгода, а девять
# секунд теряются при каждом включении. Возвращаем её на запуск по
# требованию — она это умеет и без нас, через шину.
#
# wait-online держит цель «сеть готова», которой у нас никто не ждёт: ни
# оболочка, ни агент. Шесть секунд впустую.
#
# e2scrub_reap прибирает за проверкой разделов LVM. LVM у нас не бывает —
# установщик размечает диск просто.
#
# accounts-daemon ведёт список учётных записей для чужих экранов входа. У
# нас свой, и он спрашивает систему напрямую.
#
# ModemManager (1,9 с) оставляем: без него USB-свисток так и останется
# свистком, а это не теория — ради него он и ставится.
chroot "$ROOTFS" /bin/sh -c '
  systemctl disable fwupd.service >/dev/null 2>&1 || true
  rm -f /etc/systemd/system/multi-user.target.wants/fwupd.service 2>/dev/null || true
  systemctl disable NetworkManager-wait-online.service >/dev/null 2>&1 || true
  systemctl mask NetworkManager-wait-online.service >/dev/null 2>&1 || true
  systemctl disable e2scrub_reap.service >/dev/null 2>&1 || true
  systemctl mask e2scrub_reap.service >/dev/null 2>&1 || true
  systemctl disable accounts-daemon.service >/dev/null 2>&1 || true
  systemctl disable clamav-freshclam.service >/dev/null 2>&1 || true
  systemctl mask clamav-freshclam.service >/dev/null 2>&1 || true
' || true
# Индекс пакетов мы из образа выбрасываем: со списками ISO не влезает в
# лимит на размер. Цена этого вылезает на установленной системе — apt не
# знает ни одного пакета, которого нет на диске, и на любую попытку
# что-нибудь поставить отвечает «Невозможно найти пакет». Человеку это
# читается как «такого пакета не существует», хотя дело лишь в том, что
# списков ещё не скачивали.
#
# Поэтому обновляем их сами, один раз, когда у машины впервые появится
# сеть. Служба после этого себя выключает: постоянно дёргать репозитории
# незачем, для этого есть обычное обслуживание.
cat > "$ROOTFS/usr/lib/systemd/system/glower-apt-first.service" <<'UNITEOF'
[Unit]
Description=Первое обновление списков пакетов
After=network-online.target
Wants=network-online.target
ConditionPathExists=!/var/lib/glower/apt-updated
# на живом носителе списки легли бы в оперативную память, где место дорого
ConditionPathExists=!/run/live/medium

[Service]
Type=oneshot
ExecStart=/usr/bin/apt-get update
ExecStartPost=/bin/mkdir -p /var/lib/glower
ExecStartPost=/bin/touch /var/lib/glower/apt-updated
TimeoutStartSec=600

[Install]
WantedBy=multi-user.target
UNITEOF
chmod 0644 "$ROOTFS/usr/lib/systemd/system/glower-apt-first.service"
chroot "$ROOTFS" systemctl enable glower-apt-first.service >/dev/null 2>&1 || true

chroot "$ROOTFS" systemctl enable saned.socket >/dev/null 2>&1 || true
# Сканер — это устройство на шине, и по умолчанию к нему пускают не всех.
chroot "$ROOTFS" usermod -aG scanner,lp glower >/dev/null 2>&1 || true

# Хранилище паролей отпирается тем же паролем, которым человек вошёл: PAM
# передаёт его службе прямо во время входа. Сам модуль живёт в отдельном
# пакете libpam-gnome-keyring — без него строки ниже ложатся в настройку
# впустую, PAM на каждом входе жалуется «cannot open shared object file», а
# хранилище так и остаётся запертым. Иначе хранилище есть, но заперто,
# и каждая программа спрашивает пароль от него отдельно — люди в такой
# ситуации выбирают «не сохранять», и пароли расходятся по диску открытым
# текстом, чего мы и хотели избежать.
# Строки ниже имеют смысл, только если сам модуль лежит в образе. Если его
# нет — не пишем ничего: пусть лучше хранилище останется запертым, чем PAM
# на каждом входе будет ругаться на несуществующий файл.
if ls "$ROOTFS"/usr/lib/*/security/pam_gnome_keyring.so >/dev/null 2>&1; then
  for pf in greetd greetd-greeter login; do
    [ -f "$ROOTFS/etc/pam.d/$pf" ] || continue
    grep -q pam_gnome_keyring "$ROOTFS/etc/pam.d/$pf" && continue
    {
      printf 'auth     optional  pam_gnome_keyring.so\n'
      printf 'session  optional  pam_gnome_keyring.so auto_start\n'
    } >> "$ROOTFS/etc/pam.d/$pf"
  done
else
  echo "ВНИМАНИЕ: pam_gnome_keyring.so нет в образе — хранилище паролей останется запертым" >&2
fi

# В noble модуля pam_lastlog.so больше нет, а настройка greetd на него всё
# ещё ссылается: на каждом входе в журнал падают две строки про «faulty
# module». Настоящей работы это не ломает, но мешает читать журнал, когда
# ищешь настоящую ошибку. Убираем ссылку там, где модуля действительно нет.
if ! ls "$ROOTFS"/usr/lib/*/security/pam_lastlog.so >/dev/null 2>&1; then
  for pf in "$ROOTFS"/etc/pam.d/greetd "$ROOTFS"/etc/pam.d/greetd-greeter; do
    [ -f "$pf" ] || continue
    sed -i 's/^\([^#].*pam_lastlog\.so\)/# \1/' "$pf"
  done
fi

# Экран запирает swaylock (под Wayland) или i3lock (на машинах без KMS, где
# сеанс идёт под Xorg), а пароль оба проверяют через PAM. Своей настройки в
# пакете может не оказаться — тогда PAM отказывает всем подряд, и человек
# остаётся перед запертым экраном, который не открывается вообще ничем.
for lk in swaylock i3lock; do
  [ -f "$ROOTFS/etc/pam.d/$lk" ] && continue
  printf 'auth    include  common-auth\n' > "$ROOTFS/etc/pam.d/$lk"
  chmod 0644 "$ROOTFS/etc/pam.d/$lk"
done

chroot "$ROOTFS" systemctl enable greetd.service seatd.service >/dev/null 2>&1 || true
chroot "$ROOTFS" systemctl disable glower.service >/dev/null 2>&1 || true
# первая консоль принадлежит сеансу; для разбора остаются Ctrl+Alt+F2 и дальше
chroot "$ROOTFS" systemctl mask getty@tty1.service >/dev/null 2>&1 || true
# Цель загрузки — графическая: именно её ждёт служба входа. При обычной
# многопользовательской цели greetd остаётся включённым, но не запускается —
# и машина доходит до чёрного экрана с текстовым приглашением.
chroot "$ROOTFS" systemctl set-default graphical.target >/dev/null 2>&1 || true

# --------------------------------------------------------------------------
# --------------------------------------------------------------------------
# Чистка того, чего на живой системе никто не читает.
#
# Прошивки не трогаем ни одной: образ должен заводиться на чужом железе, и
# угадывать, какая карта встретится, мы не в праве. Место берём там, где
# теряется только вес: описания пакетов, страницы руководств, переводы на
# языки, которых в системе нет, и кэш пакетного менеджера.
#
# Это не косметика. GitHub не принимает в релиз файлы больше двух гигабайт,
# и образ однажды уже упёрся в этот потолок — а всё перечисленное здесь
# никак не влияет на то, заработает ли Wi-Fi у человека.
# Собирали с ближнего зеркала, а жить системе с общедоступным: машина
# сборки стояла в чужом облаке, и её зеркало человеку за компьютером не
# ближе и не быстрее прочих.
rm -f "$ROOTFS/etc/apt/apt.conf.d/80glower-build"
rm -f "$ROOTFS/usr/sbin/policy-rc.d"
cat > "$ROOTFS/etc/apt/sources.list" <<EOF
deb $MIRROR_OUT $SUITE main universe restricted multiverse
deb $MIRROR_OUT $SUITE-updates main universe restricted multiverse
deb $MIRROR_OUT $SUITE-security main universe restricted multiverse
EOF

# --------------------------------------------------------------------------
# Наши файлы — обычным пакетом, и репозиторий, откуда придут следующие.
#
# До этого единственным способом получить новую версию была полная
# переустановка: записать флешку, загрузиться, поставить систему заново.
# А меняется в ней почти всегда одно и то же — наши файлы, несколько
# мегабайт. Теперь они лежат в пакете, пакет в репозитории, и система
# обновляется тем же apt, которым ставится всё остальное.
#
# Пакет собираем из готового корня — ровно из того, что уедет человеку, —
# и тут же ставим в этот корень: так dpkg становится хозяином наших файлов
# и знает их версию. Без этого apt не с чем было бы сравнивать новую.
PKGDIR="$(cd "$(dirname "$OUT")" && pwd)"
if command -v dpkg-deb >/dev/null; then
  PKG=$(bash "$SRC/linux/собери-пакет.sh" "$ROOTFS" "$RELEASE" "$PKGDIR")
  echo "  пакет: $(basename "$PKG")"
  cp "$PKG" "$ROOTFS/tmp/glower.deb"
  chroot "$ROOTFS" dpkg -i /tmp/glower.deb >/dev/null 2>&1 \
    || echo "  пакет не встал в образ — система будет работать, но не обновится"
  rm -f "$ROOTFS/tmp/glower.deb"
else
  echo "  нет dpkg-deb — пакет не собран, обновляться системе будет нечем"
fi

# Репозиторий: обычный каталог на GitHub, по обычному https.
#
# Подписи ключом у него нет, и это осознанный размен. Ключ нужно где-то
# хранить и кому-то доверять; мы и так целиком доверяем GitHub — оттуда
# приходит и сам образ. Канал защищён https, а подмена содержимого на
# стороне GitHub означала бы, что скомпрометирован сам источник системы, и
# подпись тем же ключом из тех же секретов ничего бы не спасла.
# Поэтому честнее написать trusted=yes прямо здесь, чем изображать
# защиту, которой нет.
install -d "$ROOTFS/etc/apt/sources.list.d"
cat > "$ROOTFS/etc/apt/sources.list.d/glower.list" <<'СПИСОК'
# Откуда GlowerOS берёт свои обновления. Обычный apt-репозиторий: его
# видит и «Магазин», и команда apt в терминале.
deb [trusted=yes] https://raw.githubusercontent.com/F11htq/Glower/apt/ ./
СПИСОК

chroot "$ROOTFS" /bin/sh -c '
  rm -rf /usr/share/doc /usr/share/man /usr/share/info /usr/share/lintian
  rm -rf /usr/share/help /usr/share/gtk-doc /usr/share/devhelp
  # переводы: оставляем русский и английский, остальные не нужны никому
  find /usr/share/locale -mindepth 1 -maxdepth 1 -type d \
       ! -name "ru*" ! -name "en*" -exec rm -rf {} + 2>/dev/null || true
  apt-get clean
  rm -rf /var/lib/apt/lists/* /var/cache/apt/archives/*.deb
' || true

step "5/6 сжатие файловой системы"
cleanup
rm -rf "$ISO"; mkdir -p "$ISO/live" "$ISO/boot/grub"
KVER="$(basename "$(ls -1 "$ROOTFS"/boot/vmlinuz-* | tail -1)" | sed 's/vmlinuz-//')"
cp "$ROOTFS/boot/vmlinuz-$KVER" "$ISO/live/vmlinuz"
cp "$ROOTFS/boot/initrd.img-$KVER" "$ISO/live/initrd"
# Сжимаем настолько плотно, насколько умеет zstd, и большими блоками.
# Уровень сжатия у zstd влияет только на время сборки: распаковка идёт с
# той же скоростью на любом уровне, так что на старой машине это ничего не
# стоит. Блок в мегабайт вместо стандартных 128 КБ даёт ещё несколько
# процентов — алгоритму есть где найти повторы.
#
# Плотность здесь не украшение: GitHub не принимает в релиз файлы больше
# двух гигабайт, и образ однажды уже упёрся в этот потолок.
mksquashfs "$ROOTFS" "$ISO/live/filesystem.squashfs" \
  -comp zstd -Xcompression-level 22 -b 1M -noappend \
  -e boot/vmlinuz-\* -e boot/initrd.img-\* -e .debootstrapped -quiet

# Своим встроенным шрифтом GRUB кириллицу не рисует: названия пунктов
# превращаются в обрывки латиницы. Кладём в образ полный шрифт Unicode и
# просим GRUB рисовать меню графически — тогда русские названия читаются.
FONT=""
for f in /usr/share/grub/unicode.pf2 /usr/share/grub/unifont.pf2; do
  [ -f "$f" ] && { FONT="$f"; break; }
done
if [ -n "$FONT" ]; then
  install -d "$ISO/boot/grub/fonts"
  cp "$FONT" "$ISO/boot/grub/fonts/unicode.pf2"
else
  echo "  ВНИМАНИЕ: шрифт GRUB не найден — русские названия в меню загрузки будут нечитаемы"
fi

cat > "$ISO/boot/grub/grub.cfg" <<'GRUB'
if loadfont /boot/grub/fonts/unicode.pf2 ; then
  set gfxmode=auto
  insmod all_video
  insmod gfxterm
  terminal_output gfxterm
fi

# Меню не показываем: человек вставил флешку, чтобы поставить систему, а не
# чтобы читать список. Установка начинается сразу.
#
# Но выбор при этом никуда не делся. Секунду загрузчик молча ждёт нажатия —
# и по Esc показывает меню целиком, вместе с «безопасной графикой» для
# машин, где обычная загрузка гаснет чёрным экраном. Прятать меню совсем
# значило бы оставить таких людей наедине с погасшим экраном; прятать его с
# оставленной дверью — просто не мешать всем остальным.
#
# Раньше меню висело восемь секунд у всех. Теперь запасной путь нужен реже:
# сеанс сам переходит на X-сервер, если Wayland не поднялся, и экран входа
# делает то же самое. «Безопасная графика» осталась на случай, когда не
# помогает и это.
set timeout=1
set timeout_style=hidden
set default=0

# Носитель делает то, за чем его выбрали. Раньше он сперва искал уже
# установленную систему и уступал ей дорогу — но человек, выбравший флешку в
# меню загрузки, хочет установщик, а не то, что стоит на диске. Мешать ему
# незачем: чтобы загрузиться с диска, достаточно вынуть флешку.

# Живая система грузится ради одного — показать установщик. Всё, что не
# ведёт к этому, здесь только отнимает время.
#
# Считали так: ядро около пяти секунд, службы около двадцати пяти, дальше
# сеанс с оконным сервером и нашей страницей. До первого нажатия выходило
# под сорок пять секунд — при том, что сама установка есть распаковка
# образа на раздел и запись загрузчика, а это чистый ввод-вывод.
#
# Ни одна из перечисленных служб установщику не нужна: сети он не просит
# (ставится то, что лежит на самой флешке), печатать некуда, модемов нет,
# стену незачем поднимать в системе, которая живёт двадцать минут и
# исчезает. По измерению на живой машине NetworkManager занимал семь
# секунд, ожидание сети — шесть, проверка файловых систем — почти шесть.
#
# Это не выключение навсегда: маска действует только на этот запуск с
# флешки. В установленной системе всё поднимется как обычно — у неё своё
# меню загрузки.
# Имя переменной латиницей. GRUB раскрывает только [A-Za-z0-9_]; с
# кириллическим именем он молча подставил бы пустоту, и все эти маски
# просто не доехали бы до ядра — а на вид всё было бы в порядке.
# Сами маски кладёт генератор glower-fast по метке glower.fast — так их
# можно снять в пробном режиме (см. linux/glower-fast-generator)
set fast="glower.fast"

menuentry "Установка GlowerOS" {
  linux /live/vmlinuz boot=live components quiet splash glower.install=1 $fast
  initrd /live/initrd
}
menuentry "Установка GlowerOS · безопасная графика (для старых машин)" {
  # Ядро не берёт на себя управление видеокартой: изображение идёт простым
  # способом, который понимает почти любое железо. Медленнее, зато видно.
  linux /live/vmlinuz boot=live components glower.install=1 nomodeset \
        modprobe.blacklist=bochs,vmwgfx,virtio_gpu,qxl,vboxvideo $fast
  initrd /live/initrd
}
menuentry "Установка GlowerOS · с сообщениями системы" {
  # Ничего не скрываем: если загрузка встанет, на экране будет видно, где.
  # И ничего не отключаем: этот пункт — запасной путь на случай, если
  # быстрая загрузка на какой-то машине не заладится. Система поднимается
  # целиком, со всеми службами, как раньше.
  linux /live/vmlinuz boot=live components glower.install=1
  initrd /live/initrd
}
menuentry "Восстановление установленной системы" {
  # Системные файлы кладутся заново, личные остаются на месте.
  linux /live/vmlinuz boot=live components quiet splash glower.install=1 glower.repair=1 $fast
  initrd /live/initrd
}
GRUB

# --------------------------------------------------------------------------
step "6/6 образ"
# без запасного пути: молча собранный незагрузочный образ хуже явной ошибки
grub-mkrescue -o "$OUT" "$ISO" -- -volid GLOWEROS

# загрузочная запись обязана быть на месте — это проверялось на живой загрузке
if ! xorriso -indev "$OUT" -report_el_torito plain 2>/dev/null | grep -q "El Torito"; then
  echo "  ОШИБКА: в образе нет загрузочной записи — грузиться он не будет"; exit 1
fi

# Потолок релиза. GitHub не принимает файлы больше двух гигабайт, и узнать
# об этом через одиннадцать минут сборки, на самом последнем шаге, — плохой
# способ. Говорим здесь и сразу.
ISOSIZE=$(stat -c %s "$OUT" 2>/dev/null || echo 0)
ISOMAX=2147483648
if [ "$ISOSIZE" -ge "$ISOMAX" ]; then
  echo
  echo "  ВНИМАНИЕ: образ больше 2 ГиБ ($(du -h "$OUT" | cut -f1))."
  echo "  GitHub такой файл в релиз не примет — сборка дойдёт до конца и упадёт"
  echo "  на выкладке. Уберите что-нибудь из списка пакетов или сожмите плотнее."
  echo
fi

echo
echo "  Готово: $OUT ($(du -h "$OUT" | cut -f1))"
echo "  Проверить:  qemu-system-x86_64 -m 3072 -cdrom $OUT"
echo "  Записать:   sudo dd if=$OUT of=/dev/sdX bs=4M status=progress"
echo
