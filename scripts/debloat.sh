#!/usr/bin/env bash
set -euo pipefail

# Debloat for ROCK 3A Android 11: remove Google GMS, telephony/TV/print/carrier
# packages and non-essential apps to minimize the system image for
# gaming/emulation while preserving all boot-critical Android 11 components
# (PermissionController, Launcher3QuickStep, NetworkStack, Shell, Keyguard,
# StorageManager, etc.). Idempotent and migrates legacy debloat blocks.

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=../config/rock3a.env
source "${ROOT_DIR}/config/rock3a.env"

: "${SOURCE_DIR:=${ROOT_DIR}/source}"
case "${SOURCE_DIR}" in
  /*) ;;
  *) SOURCE_DIR="${ROOT_DIR}/${SOURCE_DIR}" ;;
esac

MK="${SOURCE_DIR}/device/rockchip/rk356x/rk356x_rock_3a_r/rk356x_rock_3a_r.mk"
[[ -f "${MK}" ]] || { echo "device mk not found: ${MK}" >&2; exit 1; }

# Strip any previous RADXOID debloat block (both new BEGIN/END and legacy
# RADXOID_LEAN_DEBLOAT_APPLIED blocks) before appending the current safe list.
python3 - "${MK}" <<'PY'
import re
import sys
from pathlib import Path

mk_path = Path(sys.argv[1])
text = mk_path.read_text(encoding="utf-8")

# Remove managed BEGIN..END block if present.
text = re.sub(
    r"\n?# RADXOID_LEAN_DEBLOAT_BEGIN.*?# RADXOID_LEAN_DEBLOAT_END\n?",
    "\n",
    text,
    flags=re.S,
)

# Migrate legacy block (# RADXOID_LEAN_DEBLOAT_APPLIED ... , $(PRODUCT_PACKAGES)))
text = re.sub(
    r"\n?# RADXOID_LEAN_DEBLOAT_APPLIED\nPRODUCT_PACKAGES := \$\(filter-out .*?, \$\(PRODUCT_PACKAGES\)\)\n?",
    "\n",
    text,
    flags=re.S,
)

text = text.rstrip() + "\n"
mk_path.write_text(text, encoding="utf-8")
PY

# Keep comments OUTSIDE $(filter-out ...): GNU Make treats '#' inside function
# arguments as literal words, not comments.
# Never filter out boot-critical packages: PermissionController, Launcher3,
# Launcher3QuickStep, NetworkStack, Shell, Keyguard, StorageManager,
# ContactsProvider, Provision, KeyChain, ProxyHandler, PacProcessor.
cat >> "${MK}" <<'EOF'

# RADXOID_LEAN_DEBLOAT_BEGIN
# Safe lean package filter-out (GMS, telephony, TV, print, carrier, optional apps).
PRODUCT_PACKAGES := $(filter-out \
    GmsCore \
    GoogleServicesFramework \
    Phonesky \
    GoogleOneTimeInitializer \
    GoogleLoginService \
    GoogleBackupTransport \
    GooglePartnerSetup \
    GoogleCalendarSyncAdapter \
    GoogleContactsSyncAdapter \
    GoogleFeedback \
    GooglePlayServices \
    Phone \
    TeleService \
    TelephonyProvider \
    MmsService \
    Stk \
    ImsService \
    ImsTelephony \
    TvSettings \
    TvProvider \
    LiveTvChannel \
    TvInputDtv \
    TvInputPassthrough \
    TvRemoteService \
    TvRemoteProvider \
    PrintSpooler \
    PrintRecommendationService \
    PrintServiceBroker \
    CarrierConfig \
    CarrierServices \
    CarrierDefaultApp \
    Launcher3QuickStepGo \
    LiveWallpapers \
    LiveWallpapersPicker \
    WallpaperPicker \
    Gallery2 \
    GalleryNew \
    Books \
    PlayBooks \
    Music \
    PlayMusic \
    MusicFX \
    Videos \
    PlayMovies \
    VideoPlayer \
    MovieStudio \
    News \
    PlayNewsstand \
    Magazines \
    Email \
    Exchange \
    Exchange2 \
    Contacts \
    Calendar \
    CalendarSyncAdapter \
    Calculator \
    CalculatorGoogle \
    DeskClock \
    SoundRecorder \
    FMRadio \
    Radio \
    BasicDreams \
    CellBroadcastReceiver \
    CellBroadcastService \
    EmergencyInfo \
    DevelopmentSettings \
    Bugreporter \
    TalkBack \
    SwitchAccess \
    , $(PRODUCT_PACKAGES))
# RADXOID_LEAN_DEBLOAT_END
EOF

pkg_count=$(sed -n '/# RADXOID_LEAN_DEBLOAT_BEGIN/,/# RADXOID_LEAN_DEBLOAT_END/p' "${MK}" | grep -c '^    [A-Za-z]')
echo "debloat: ${MK} filtered (${pkg_count} non-critical packages)"
