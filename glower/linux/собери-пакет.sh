#!/bin/bash
# ==========================================================================
#  Пакет GlowerOS: всё наше — одним .deb
#
#  Зачем это вообще. Раньше единственным способом получить новую версию
#  была полная переустановка: записать флешку, загрузиться, поставить
#  систему заново. Между тем меняется в ней почти всегда одно и то же —
#  наши файлы: оболочка, агент, панель, сценарии. Несколько мегабайт.
#
#  Теперь они лежат в обычном пакете, а пакет — в обычном репозитории.
#  Система обновляется так же, как обновляется любая другая: нажатием в
#  «Параметрах», через тот же apt, которым ставятся все прочие программы.
#  Ничего своего для этого писать не пришлось: apt, dpkg и Магазин уже
#  умеют всё, что нужно.
#
#  Пакет собирается из готового корня образа, а не из исходного дерева, —
#  ровно из того, что и уедет человеку. Так список файлов не может
#  разойтись со сборкой: он и есть сборка.
#
#  Имена переменных латиницей: bash кириллических не понимает.
# ==========================================================================
set -eu

ROOTFS=${1:-}
VERSION=${2:-}
OUTDIR=${3:-}

if [ -z "$ROOTFS" ] || [ -z "$VERSION" ] || [ -z "$OUTDIR" ]; then
  echo "как звать: собери-пакет.sh <корень образа> <версия> <куда положить .deb>" >&2
  exit 2
fi

# Версия для dpkg должна начинаться с цифры и не знает букв в начале:
# из «v10.2» делаем «10.2», из «v10.2-3-gabcdef» — «10.2+3.gabcdef».
# Иначе apt не сможет сравнить её с предыдущей и обновление не предложит.
DEB_VER=$(printf '%s' "$VERSION" | sed 's/^v//; s/-/+/; s/-/./g')
case "$DEB_VER" in [0-9]*) ;; *) DEB_VER="0+$DEB_VER" ;; esac

BUILD=$(mktemp -d)
# mktemp делает каталог доступным только хозяину, и корень пакета выходит с
# правами 700: распакованная система получила бы каталог, в который никто,
# кроме root, не войдёт.
chmod 755 "$BUILD"
trap 'rm -rf "$BUILD"' EXIT

# --------------------------------------------------------------------------
# Что кладём в пакет.
#
# Только то, чем никто, кроме нас, не владеет. Чужой файл — например,
# /etc/xdg/foot/foot.ini из пакета foot — положить нельзя: dpkg откажется
# ставить пакет, который лезет на чужую территорию, и обновление встанет.
# Поэтому всё своё живёт в /usr/share/glower, а настройки чужим программам
# мы отдаём отдельным каталогом, не подменяя их файлов.
#
# Каталоги берём целиком: добавленный в них файл попадёт в пакет сам.
# Отдельные имена в /usr/bin перечислены руками — там наши файлы лежат
# вперемешку с системными, и шаблон «всё подряд» унёс бы чужое.
OUR_DIRS="usr/share/glower usr/share/plymouth/themes/glower"
OUR_FILES="usr/bin/glower-session usr/bin/glower-install usr/bin/glower-fix
            usr/bin/glower-open-package usr/bin/glower-shot usr/bin/glower-clip-note
            usr/bin/glower-menu usr/bin/glower-desk usr/bin/glower-exe
            usr/bin/glower-tray usr/bin/glower-greeter usr/bin/glower-panel usr/bin/glower-admin
            usr/bin/glower-lock usr/bin/glower-login usr/bin/glower-notepad usr/bin/glower-calc usr/bin/glower-files usr/bin/glower-settings usr/bin/glower-store usr/bin/glower-taskmgr usr/bin/glower-photos usr/bin/glower-snip usr/bin/glower-installer usr/bin/glower-music
            usr/share/pixmaps/glower.png
            usr/share/icons/hicolor/64x64/apps/glower.png usr/share/icons/hicolor/256x256/apps/glower.png usr/share/icons/hicolor/512x512/apps/glower.png
            usr/share/icons/hicolor/64x64/apps/distributor-logo.png usr/share/icons/hicolor/256x256/apps/distributor-logo.png usr/share/icons/hicolor/512x512/apps/distributor-logo.png
            usr/bin/glower-wm usr/bin/glower-paint usr/bin/glower-calendar usr/bin/glower-clock usr/bin/glower-todo usr/bin/glower-props usr/bin/glower-scan usr/bin/glower-splash usr/bin/glower-hang usr/bin/glower-run usr/bin/glower-control
            usr/lib/systemd/system/plymouth-quit.service.d/glower-retain.conf
            etc/pam.d/glower-lock usr/bin/врач
            etc/apt/apt.conf.d/80glower-net etc/modprobe.d/glower-wl.conf etc/modprobe.d/glower-wifi.conf etc/NetworkManager/conf.d/glower-wifi.conf etc/NetworkManager/dispatcher.d/90-glower-wifi-powersave usr/bin/glower-wifi-antenna usr/bin/glower-sleep usr/lib/systemd/system-sleep/glower-sleep usr/lib/sysctl.d/80-glower-perf.conf usr/lib/modules-load.d/glower-ntsync.conf usr/lib/udev/rules.d/70-glower-ntsync.rules usr/share/drirc.d/50-glower-games.conf usr/lib/udev/rules.d/80-glower-wifi-antenna.rules usr/bin/glower-rescue usr/lib/systemd/system/glower-rescue.service usr/lib/systemd/system/multi-user.target.wants/glower-rescue.service
            usr/bin/vrach usr/bin/dhfx
            usr/share/applications/glower.desktop
            usr/share/applications/glower-exe.desktop
            usr/share/applications/glower-package.desktop
            usr/share/applications/glower-notepad.desktop usr/share/applications/glower-photos.desktop
            usr/share/applications/glower-paint.desktop usr/share/applications/glower-music.desktop
            usr/share/applications/glower-files.desktop
            usr/share/applications/gloweros-mimeapps.list usr/share/applications/labwc-mimeapps.list
            usr/share/glib-2.0/schemas/90_glower.gschema.override
            etc/glower-release"

found=0
for d in $OUR_DIRS; do
  [ -d "$ROOTFS/$d" ] || continue
  mkdir -p "$BUILD/$(dirname "$d")"
  cp -a "$ROOTFS/$d" "$BUILD/$d"
  found=1
done
for f in $OUR_FILES; do
  [ -e "$ROOTFS/$f" ] || continue
  mkdir -p "$BUILD/$(dirname "$f")"
  cp -a "$ROOTFS/$f" "$BUILD/$f"
  found=1
done
[ "$found" = 1 ] || { echo "в корне образа не нашлось ни одного нашего файла" >&2; exit 1; }

# Рабочий стол — настоящая программа под процессор, а не сценарий. С ней
# пакет перестаёт быть «для всех архитектур»: он для amd64, как и сам
# образ. Без неё (сборка без Rust) — пакет «all» со сценариями и агентом.
ARCH=all
DEPS_EXTRA=
if [ -e "$BUILD/usr/bin/glower-panel" ]; then
  ARCH=amd64
  DEPS_EXTRA=", libgtk-3-0t64 | libgtk-3-0, libgtk-layer-shell0, libpam0g, adwaita-icon-theme, librsvg2-common, wtype, wlsunset, swayidle, wl-clipboard, wf-recorder, libarchive-tools, gvfs-backends, dconf-gsettings-backend | gsettings-backend, gsettings-desktop-schemas, gnome-themes-extra, rsync, udisks2"
fi
# Свой оконный сервер рисует прямо на видеокарте и сам открывает устройства
if [ -e "$BUILD/usr/bin/glower-wm" ]; then
  DEPS_EXTRA="$DEPS_EXTRA, libseat1, libinput10, libgbm1, libxkbcommon0, libegl1, xwayland"
fi

# Размер пакета apt показывает человеку — считаем честно.
SIZE=$(du -sk "$BUILD" | cut -f1)

mkdir -p "$BUILD/DEBIAN"
cat > "$BUILD/DEBIAN/control" <<CONTROL
Package: glower
Version: $DEB_VER
Section: misc
Priority: optional
Architecture: $ARCH
Maintainer: GlowerOS <noreply@glower.local>
Installed-Size: $SIZE
Depends: python3, nodejs, labwc, systemd-timesyncd | time-daemon, iputils-ping$DEPS_EXTRA
Description: GlowerOS — оболочка, агент и сценарии системы
 Всё, что делает из Ubuntu систему GlowerOS: рабочий стол и панель,
 агент, экран входа, установщик, приёмник лотка и вспомогательные
 сценарии. Обновляется обычным путём, вместе со всей системой.
CONTROL

# Заставка загрузки живёт не только в /usr/share/plymouth: при включении
# её показывают из initramfs — маленького образа, который ядро грузит
# первым. Новая тема без его пересборки появилась бы только после
# следующего обновления ядра. Просим initramfs-tools пересобрать его —
# обычным триггером, тем же, которым пользуются пакеты тем Plymouth в
# самой Ubuntu. Это не перезапуск чего-либо: машина работает как работала,
# новое увидят при следующем включении.
printf 'activate-noawait update-initramfs\n' > "$BUILD/DEBIAN/triggers"

# Ничего после установки пакет не делает — и это сознательно.
#
# Файлы обновились, но в памяти машины живёт прежнее: оболочка уже
# прочитала свои страницы, агент работает старый. Перезапустить их втихую
# значит закрыть человеку всё открытое посреди работы. Поэтому пакет молчит,
# а «Параметры», поставив обновление, скажут словами: новая версия
# заработает после выхода и входа.

mkdir -p "$OUTDIR"
NAME="glower_${DEB_VER}_${ARCH}.deb"
dpkg-deb --root-owner-group --build "$BUILD" "$OUTDIR/$NAME" >/dev/null
echo "$OUTDIR/$NAME"
