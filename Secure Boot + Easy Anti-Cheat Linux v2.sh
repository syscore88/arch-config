#!/usr/bin/env bash

set -euo pipefail 

detect_system_lang() {
    local sys_lang="${LC_ALL:-${LC_MESSAGES:-${LANG:-}}}"
    sys_lang="${sys_lang//\"/}"
    sys_lang="${sys_lang//\'/}"
    if [[ "$sys_lang" == pl* ]]; then
        echo "pl"
    else
        echo "en"
    fi
}
SCRIPT_LANG="$(detect_system_lang)"

RED=$'\e[31m'; GRN=$'\e[32m'; YLW=$'\e[33m'; BLU=$'\e[34m'; RST=$'\e[0m'
_pick_msg() { [[ "$SCRIPT_LANG" == "pl" ]] && echo "$1" || echo "$2"; }
info() { local m; m="$(_pick_msg "$1" "$2")"; echo "${GRN}[+]${RST} $m"; }
warn() { local m; m="$(_pick_msg "$1" "$2")"; echo "${YLW}[!]${RST} $m"; }
die()  { local m; m="$(_pick_msg "$1" "$2")"; echo "${RED}[x]${RST} $m" >&2; exit 1; }

SUDO_KEEPALIVE_PID=""
DO_REBOOT=0
REBOOT_TO_FIRMWARE=0

cleanup_on_exit() {
    local exit_code=$?
    if [[ -n "${SUDO_KEEPALIVE_PID:-}" ]]; then
        kill "$SUDO_KEEPALIVE_PID" 2>/dev/null || true
        wait "$SUDO_KEEPALIVE_PID" 2>/dev/null || true
    fi
    if [[ "$exit_code" -eq 0 && "${DO_REBOOT:-0}" == "1" ]]; then
        if [[ "${REBOOT_TO_FIRMWARE:-0}" == "1" ]]; then
            sudo systemctl reboot --firmware-setup || sudo systemctl reboot
        else
            sudo systemctl reboot
        fi
    else
        sudo -k 2>/dev/null || true
    fi
}
trap cleanup_on_exit EXIT

MODE=""
LABEL="Arch Linux"
GRUB_ID="GRUB"
WITH_EAC=""
BOOT_EAC=0
WITH_FWUPD=1
USE_MICROSOFT=1
FIRMWARE_BUILTIN="auto"
NO_FIRMWARE_SETUP=0
SKIP_UPDATE=0
SIGNED_COUNT=0
CACHYOS_REPO_KEY="882DCFE48E2051D48E2562ABF3B607488DB35A47"
CACHYOS_REPO_SERVER='https://mirror.cachyos.org/repo/$arch/$repo'
EAC_ENTRY_NAME="cachyos-eac.conf"

usage() {
    if [[ "$SCRIPT_LANG" == "pl" ]]; then
        cat <<EOF
Użycie: $0 [opcje]
  --mode=systemd-boot|grub|refind|limine|efistub   wymuś tryb (domyślnie autodetekcja)
  --eac                                            instaluj Secure Boot + Easy Anti-Cheat (bez pytania)
  --no-eac                                         instaluj tylko Secure Boot (bez pytania)
  --boot-eac                                       jednorazowy restart do wpisu Easy Anti-Cheat
  --label=NAZWA                                    etykieta wpisu EFISTUB (domyślnie "Arch Linux")
  --no-fwupd                                       pomiń podpisywanie i konfigurację fwupd
  --no-microsoft                                   nie dodawaj kluczy Microsoft
  --no-firmware-builtin                            nie używaj --firmware-builtin
  --firmware-builtin                               wymuś --firmware-builtin
  --skip-update                                    pomiń pełną aktualizację systemu (pacman -Syu)
  --no-firmware-setup                              zamiast restartu do UEFI wykonaj zwykły restart
  -h, --help                                       pomoc
EOF
    else
        cat <<EOF
Usage: $0 [options]
  --mode=systemd-boot|grub|refind|limine|efistub   force mode (autodetected by default)
  --eac                                            install Secure Boot + Easy Anti-Cheat (skip prompt)
  --no-eac                                         install Secure Boot only (skip prompt)
  --boot-eac                                       one-shot reboot into the Easy Anti-Cheat entry
  --label=NAME                                     EFISTUB entry label (default "Arch Linux")
  --no-fwupd                                       skip fwupd signing and configuration
  --no-microsoft                                   do not enroll Microsoft keys
  --no-firmware-builtin                            do not use --firmware-builtin
  --firmware-builtin                               force --firmware-builtin
  --skip-update                                    skip full system update (pacman -Syu)
  --no-firmware-setup                              perform a regular reboot instead of rebooting into UEFI
  -h, --help                                       help
EOF
    fi
}

for arg in "$@"; do
    case "$arg" in
        --mode=*) MODE="${arg#--mode=}" ;;
        --eac) WITH_EAC=1 ;;
        --no-eac) WITH_EAC=0 ;;
        --boot-eac) BOOT_EAC=1 ;;
        --label=*) LABEL="${arg#--label=}" ;;
        --no-fwupd) WITH_FWUPD=0 ;;
        --no-microsoft) USE_MICROSOFT=0 ;;
        --no-firmware-builtin) FIRMWARE_BUILTIN="no" ;;
        --firmware-builtin) FIRMWARE_BUILTIN="yes" ;;
        --skip-update) SKIP_UPDATE=1 ;;
        --no-firmware-setup) NO_FIRMWARE_SETUP=1 ;;
        -h|--help) usage; exit 0 ;;
        *) usage; die "Nieznana opcja: $arg" "Unknown option: $arg" ;;
    esac
done

case "$MODE" in
    ""|systemd-boot|grub|refind|limine|efistub) ;;
    *) die "Nieprawidłowy tryb: $MODE" "Invalid mode: $MODE" ;;
esac

[[ $EUID -ne 0 ]] || die "Nie uruchamiaj skryptu jako root. Uruchom jako zwykły użytkownik z sudo." \
                         "Do not run this script as root. Run it as a regular user with sudo."
command -v sudo >/dev/null 2>&1 || die "Brak polecenia sudo." "sudo command not found."
[[ -d /sys/firmware/efi ]] || die "System nie jest uruchomiony w trybie UEFI." "The system is not booted in UEFI mode."
command -v pacman >/dev/null 2>&1 || die "To nie jest Arch Linux (brak pacman)." "This is not Arch Linux (pacman not found)."

detect_board_vendor() {
    local v=""
    if [[ -r /sys/devices/virtual/dmi/id/board_vendor ]]; then
        v="$(cat /sys/devices/virtual/dmi/id/board_vendor 2>/dev/null || true)"
    fi
    if [[ -z "$v" && -r /sys/devices/virtual/dmi/id/sys_vendor ]]; then
        v="$(cat /sys/devices/virtual/dmi/id/sys_vendor 2>/dev/null || true)"
    fi
    echo "$v"
}

is_steam_deck() {
    local p=""
    if [[ -r /sys/devices/virtual/dmi/id/product_name ]]; then
        p="$(cat /sys/devices/virtual/dmi/id/product_name 2>/dev/null || true)"
    fi
    grep -qiE '^(Jupiter|Galileo|Steam Deck)$' <<< "$p"
}

if is_steam_deck; then
    die "Steam Deck nie ma standardowego przełącznika Secure Boot w UEFI - przerywam ze względów bezpieczeństwa." \
        "Steam Deck has no standard Secure Boot toggle in UEFI - aborting for safety."
fi

ask_eac_mode() {
    local choice=""
    while true; do
        if [[ "$SCRIPT_LANG" == "pl" ]]; then
            echo "${BLU}==> Wybierz tryb konfiguracji:${RST}"
            echo "  1) Tylko Secure Boot"
            echo "  2) Secure Boot + Easy Anti-Cheat (Linux v2)"
            echo -en "${BLU}==> Wybór [1/2]: ${RST}"
        else
            echo "${BLU}==> Choose setup mode:${RST}"
            echo "  1) Secure Boot only"
            echo "  2) Secure Boot + Easy Anti-Cheat (Linux v2)"
            echo -en "${BLU}==> Choice [1/2]: ${RST}"
        fi
        if [[ -r /dev/tty ]]; then
            if ! read -r choice < /dev/tty; then
                die "Przerwano wybór trybu." "Mode selection aborted."
            fi
        else
            if ! read -r choice; then
                die "Przerwano wybór trybu." "Mode selection aborted."
            fi
        fi
        case "$choice" in
            1)
                WITH_EAC=0
                info "Wybrano: tylko Secure Boot." "Selected: Secure Boot only."
                return 0
                ;;
            2)
                WITH_EAC=1
                info "Wybrano: Secure Boot + Easy Anti-Cheat (Linux v2)." \
                     "Selected: Secure Boot + Easy Anti-Cheat (Linux v2)."
                return 0
                ;;
            *)
                warn "Wpisz 1 lub 2." "Enter 1 or 2."
                ;;
        esac
    done
}

if [[ $BOOT_EAC -eq 0 && -z "$WITH_EAC" ]]; then
    ask_eac_mode
fi

BOARD_VENDOR="$(detect_board_vendor)"
IS_ASUS=0
IS_GIGABYTE=0
IS_MSI=0
if grep -qiE 'asus|asustek' <<< "$BOARD_VENDOR"; then
    IS_ASUS=1
elif grep -qi 'gigabyte' <<< "$BOARD_VENDOR"; then
    IS_GIGABYTE=1
elif grep -qiE 'msi|micro-star' <<< "$BOARD_VENDOR"; then
    IS_MSI=1
fi

print_uefi_setup_mode_hints() {
    if [[ $IS_ASUS -eq 1 ]]; then
        warn "ASUS: Boot -> Secure Boot -> Secure Boot Mode: Custom -> Key Management -> Delete all Secure Boot Variables." \
             "ASUS: Boot -> Secure Boot -> Secure Boot Mode: Custom -> Key Management -> Delete all Secure Boot Variables."
    elif [[ $IS_MSI -eq 1 ]]; then
        warn "MSI: Secure Boot Mode: Custom, kompatybilność: Maximum Security, następnie usuń klucze w Key Management." \
             "MSI: Secure Boot Mode: Custom, compatibility: Maximum Security, then delete keys in Key Management."
    elif [[ $IS_GIGABYTE -eq 1 ]]; then
        warn "Gigabyte: wybierz Reset to Setup Mode, odrzuć 'Reset without saving', zapisz (Save & Exit) i wybierz bootloader w Boot Override." \
             "Gigabyte: select Reset to Setup Mode, reject 'Reset without saving', Save & Exit and pick your bootloader in Boot Override."
    else
        warn "W UEFI przełącz Secure Boot w tryb Setup Mode (Reset to Setup Mode / wyczyść klucze) i pozostaw Secure Boot wyłączony." \
             "In UEFI switch Secure Boot to Setup Mode (Reset to Setup Mode / clear keys) and keep Secure Boot disabled."
    fi
}

print_uefi_enable_hints() {
    if [[ $IS_ASUS -eq 1 ]]; then
        warn "ASUS: aby włączyć Secure Boot ustaw Boot -> Secure Boot -> OS Type: Windows UEFI Mode oraz Secure Boot Mode: Custom." \
             "ASUS: to enable Secure Boot set Boot -> Secure Boot -> OS Type: Windows UEFI Mode and Secure Boot Mode: Custom."
    elif [[ $IS_MSI -eq 1 ]]; then
        warn "MSI: ustaw Secure Boot Mode: Custom, Maximum Security i włącz Secure Boot." \
             "MSI: set Secure Boot Mode: Custom, Maximum Security and enable Secure Boot."
    fi
}

sudo -v

(
    set +e
    trap - ERR
    while kill -0 "$$" 2>/dev/null; do
        sleep 50
        kill -0 "$$" 2>/dev/null || exit 0
        sudo -n -v 2>/dev/null || exit 0
    done
) </dev/null >/dev/null 2>&1 &
SUDO_KEEPALIVE_PID=$!

find_files() {
    { sudo find "$1" -mindepth "$3" -maxdepth "$3" -type f -iname "$2" 2>/dev/null || true; } | sort
}

detect_esp() {
    local p
    if command -v bootctl >/dev/null 2>&1; then
        p=$(sudo bootctl --print-esp-path 2>/dev/null || true)
        if [[ -n "$p" && -d "$p" ]]; then
            sudo ls "$p" >/dev/null 2>&1 || true
            if findmnt -M "$p" -t vfat,msdos -no FSTYPE 2>/dev/null | grep -qxE 'vfat|msdos'; then
                echo "$p"
                return 0
            fi
        fi
    fi
    for p in /boot /efi /boot/efi; do
        [[ -d "$p" ]] || continue
        sudo ls "$p" >/dev/null 2>&1 || true
        if findmnt -M "$p" -t vfat,msdos -no FSTYPE 2>/dev/null | grep -qxE 'vfat|msdos'; then
            echo "$p"
            return 0
        fi
    done
    return 1
}

ESP=$(detect_esp) || die "Nie można wykryć partycji ESP." "Unable to detect the ESP partition."
info "ESP: $ESP" "ESP: $ESP"
if [[ -n "$BOARD_VENDOR" ]]; then
    info "Producent płyty głównej: $BOARD_VENDOR" "Motherboard vendor: $BOARD_VENDOR"
fi

detect_mode() {
    if sudo test -f /boot/limine.conf || sudo test -f "$ESP/limine.conf" \
        || [[ -n "$(find_files "$ESP/EFI/limine" '*.efi' 1)" ]] \
        || efibootmgr -v 2>/dev/null | grep -qi 'limine'; then
        echo limine
        return 0
    fi
    if [[ -n "$(find_files "$ESP/EFI/refind" 'refind_x64.efi' 1)" ]] \
        || efibootmgr -v 2>/dev/null | grep -qi 'refind'; then
        echo refind
        return 0
    fi
    if command -v bootctl >/dev/null 2>&1 && sudo bootctl is-installed >/dev/null 2>&1; then
        echo systemd-boot
        return 0
    fi
    if command -v grub-install >/dev/null 2>&1; then
        if [[ -n "$(find_files "$ESP/EFI" grubx64.efi 2)" ]] || efibootmgr -v 2>/dev/null | grep -qi 'grubx64'; then
            echo grub
            return 0
        fi
    fi
    if efibootmgr -v 2>/dev/null | grep -qiE 'vmlinuz|EFI.Linux.*\.efi'; then
        echo efistub
        return 0
    fi
    if [[ -n "$(find_files "$ESP" 'vmlinuz-*' 1)" ]] || [[ -n "$(find_files "$ESP/EFI/Linux" '*.efi' 1)" ]]; then
        echo efistub
        return 0
    fi
    return 1
}

if [[ -z "$MODE" ]]; then
    MODE=$(detect_mode) || die "Nie wykryto systemd-boot, GRUB, rEFInd, Limine ani EFISTUB. Użyj --mode=." \
                               "Neither systemd-boot, GRUB, rEFInd, Limine nor EFISTUB was detected. Use --mode=."
    info "Wykryty tryb: $MODE" "Detected mode: $MODE"
else
    info "Wymuszony tryb: $MODE" "Forced mode: $MODE"
fi

boot_into_eac() {
    local boot_num
    if [[ "$MODE" == "systemd-boot" ]]; then
        sudo test -f "$ESP/loader/entries/$EAC_ENTRY_NAME" || die "Brak wpisu $ESP/loader/entries/$EAC_ENTRY_NAME. Uruchom najpierw konfigurację." \
                                                                   "Missing $ESP/loader/entries/$EAC_ENTRY_NAME. Run setup first."
        info "Ustawianie jednorazowego rozruchu systemd-boot na $EAC_ENTRY_NAME..." \
             "Setting one-shot systemd-boot entry to $EAC_ENTRY_NAME..."
        sudo bootctl set-oneshot "$EAC_ENTRY_NAME"
    else
        boot_num=$(efibootmgr -v 2>/dev/null | awk 'tolower($0) ~ /cachyos eac/ { sub(/^Boot/, "", $1); sub(/\*$/, "", $1); print $1; exit }')
        [[ -n "$boot_num" ]] || die "Nie znaleziono wpisu UEFI 'CachyOS EAC'. Uruchom najpierw konfigurację." \
                                    "UEFI entry 'CachyOS EAC' not found. Run setup first."
        info "Ustawianie UEFI BootNext na Boot$boot_num (CachyOS EAC)..." \
             "Setting UEFI BootNext to Boot$boot_num (CachyOS EAC)..."
        sudo efibootmgr --bootnext "$boot_num" >/dev/null
    fi
    DO_REBOOT=1
    REBOOT_TO_FIRMWARE=0
    info "Restart do systemu z Easy Anti-Cheat..." "Rebooting into Easy Anti-Cheat..."
    exit 0
}

if [[ $BOOT_EAC -eq 1 ]]; then
    boot_into_eac
fi

ensure_cachyos_repo() {
    local last_repo
    if ! sudo gpg --homedir /etc/pacman.d/gnupg --batch --no-permission-warning --no-auto-check-trustdb \
        --list-keys --with-colons 2>/dev/null | grep -q "$CACHYOS_REPO_KEY"; then
        info "Importowanie i podpisywanie klucza repozytorium CachyOS..." \
             "Importing and locally signing CachyOS repository key..."
        sudo pacman-key --recv-keys "$CACHYOS_REPO_KEY" --keyserver keyserver.ubuntu.com
        sudo pacman-key --lsign-key "$CACHYOS_REPO_KEY"
    fi

    if pacman-conf --repo-list 2>/dev/null | grep -qx 'cachyos'; then
        last_repo=$(pacman-conf --repo-list 2>/dev/null | tail -n1)
        if [[ "$last_repo" != "cachyos" ]]; then
            warn "Repozytorium [cachyos] nie jest na końcu /etc/pacman.conf - może nadpisywać pakiety Arch." \
                 "The [cachyos] repository is not at the end of /etc/pacman.conf - it may replace Arch packages."
        fi
    else
        info "Dodawanie repozytorium [cachyos] na końcu /etc/pacman.conf (poniżej repozytoriów Arch)..." \
             "Adding [cachyos] repository at the end of /etc/pacman.conf (below Arch repositories)..."
        printf '\n[cachyos]\nServer = %s\n' "$CACHYOS_REPO_SERVER" | sudo tee -a /etc/pacman.conf >/dev/null
    fi
}

check_eac_prerequisites() {
    local tpm_ver=""
    if [[ -r /sys/class/tpm/tpm0/tpm_version_major ]]; then
        tpm_ver=$(cat /sys/class/tpm/tpm0/tpm_version_major 2>/dev/null || true)
    fi
    if [[ "$tpm_ver" != "2" && ! -e /dev/tpmrm0 ]]; then
        die "Brak TPM 2.0 - Easy Anti-Cheat Linux v2 wymaga włączonego TPM 2.0 (AMD fTPM / Intel PTT) w UEFI." \
            "TPM 2.0 not found - Easy Anti-Cheat Linux v2 requires TPM 2.0 (AMD fTPM / Intel PTT) enabled in UEFI."
    fi

    if [[ ! -e /sys/firmware/acpi/tables/DMAR && ! -e /sys/firmware/acpi/tables/IVRS ]] \
        && ! compgen -G "/sys/kernel/iommu_groups/*" >/dev/null 2>&1; then
        die "Brak aktywnego IOMMU - Easy Anti-Cheat Linux v2 wymaga włączonego IOMMU (AMD-Vi / Intel VT-d) w UEFI." \
            "Active IOMMU not found - Easy Anti-Cheat Linux v2 requires IOMMU (AMD-Vi / Intel VT-d) enabled in UEFI."
    fi

    if command -v dkms >/dev/null 2>&1 && [[ -n "$(dkms status 2>/dev/null || true)" ]]; then
        warn "Wykryto moduły DKMS - nie załadują się na jądrze linux-cachyos-eac (normalne jądro Arch działa bez zmian)." \
             "DKMS modules detected - they will not load on linux-cachyos-eac (your normal Arch kernel is unaffected)."
    fi

    if [[ "$ESP" != "/boot" ]]; then
        local boot_src
        boot_src=$(findmnt -T /boot -no SOURCE 2>/dev/null | head -n1 || true)
        if [[ -n "$boot_src" ]] && lsblk -no TYPE "$boot_src" 2>/dev/null | grep -qi 'crypt'; then
            die "Katalog /boot znajduje się na zaszyfrowanej partycji poza ESP ($ESP). Kopiowanie initramfs na nieszyfrowaną partycję ESP jest niebezpieczne." \
                "/boot is on an encrypted partition outside the ESP ($ESP). Copying initramfs to an unencrypted ESP is unsafe."
        fi
    fi

    warn "Uwaga: zmiana kluczy Secure Boot zmienia pomiary TPM. Upewnij się, że masz klucz BitLocker / hasło LUKS." \
         "Note: changing Secure Boot keys alters TPM measurements. Ensure you have your BitLocker recovery key / LUKS passphrase."
}

detect_eac_extra_pkgs() {
    local -a pkgs=()
    if pacman -Qq 2>/dev/null | grep -qE '^nvidia-580xx'; then
        pkgs+=(cachyos/linux-cachyos-eac-nvidia-580xx)
    elif pacman -Qq 2>/dev/null | grep -qE '^(nvidia-open|nvidia-open-dkms|nvidia-open-lts|nvidia|nvidia-dkms|nvidia-lts|nvidia-utils)$'; then
        pkgs+=(cachyos/linux-cachyos-eac-nvidia-open)
        warn "Instaluję linux-cachyos-eac-nvidia-open (Turing / GTX 16 / RTX 20+). Dla kart Maxwell/Pascal/Volta (GTX 750/900/10xx) zamień na linux-cachyos-eac-nvidia-580xx." \
             "Installing linux-cachyos-eac-nvidia-open (Turing / GTX 16 / RTX 20+). For Maxwell/Pascal/Volta (GTX 750/900/10xx) replace with linux-cachyos-eac-nvidia-580xx." >&2
    fi
    if pacman -Qq 2>/dev/null | grep -qE '^(zfs-dkms|zfs-utils)$'; then
        pkgs+=(cachyos/linux-cachyos-eac-zfs)
    fi
    if pacman -Qq 2>/dev/null | grep -qE '^(r8125|r8125-dkms)$'; then
        pkgs+=(cachyos/linux-cachyos-eac-r8125)
    fi
    if [[ "$ESP" != "/boot" ]]; then
        pkgs+=(cachyos/cachyos-eac-grub-hook)
    fi
    if (( ${#pkgs[@]} > 0 )); then
        printf '%s\n' "${pkgs[@]}"
    fi
}

if [[ $WITH_EAC -eq 1 ]]; then
    check_eac_prerequisites
    ensure_cachyos_repo
    info "Instalacja narzędzi Secure Boot i pakietów Easy Anti-Cheat z repozytorium CachyOS..." \
         "Installing Secure Boot tools and Easy Anti-Cheat packages from the CachyOS repository..."
    if command -v sbctl >/dev/null 2>&1; then
        sudo env ESP_PATH="$ESP" sbctl remove-file /usr/lib/systemd/boot/efi/systemd-bootx64.efi 2>/dev/null || true
    fi
    sudo rm -f /usr/lib/systemd/boot/efi/systemd-bootx64.efi.signed

    mapfile -t EAC_EXTRA_PKGS < <(detect_eac_extra_pkgs)
    EAC_PKGS=(sbctl sbsigntools tpm2-tools efibootmgr cachyos/cachyos-eac-signing-key cachyos/linux-cachyos-eac cachyos/systemd-boot-cachyos-signed)
    if (( ${#EAC_EXTRA_PKGS[@]} > 0 )); then
        EAC_PKGS+=("${EAC_EXTRA_PKGS[@]}")
    fi

    if [[ $SKIP_UPDATE -eq 0 ]]; then
        sudo pacman -Syu --needed --noconfirm "${EAC_PKGS[@]}"
    else
        sudo pacman -Sy --needed --noconfirm "${EAC_PKGS[@]}"
    fi
else
    info "Instalacja wymaganych pakietów..." "Installing required packages..."
    sudo pacman -S --needed --noconfirm sbctl efibootmgr
fi

read_sbctl_status() {
    SB_STATUS="$(sudo env LC_ALL=C ESP_PATH="$ESP" sbctl status 2>/dev/null || true)"
    IS_INSTALLED=0
    IS_SETUP=0
    IS_SECURE_BOOT=0
    if grep -i 'Installed:' <<< "$SB_STATUS" | grep -qi 'sbctl is installed'; then
        IS_INSTALLED=1
    fi
    if grep -i 'Setup Mode:' <<< "$SB_STATUS" | grep -qi 'enabled'; then
        IS_SETUP=1
    fi
    if grep -i 'Secure Boot:' <<< "$SB_STATUS" | grep -qi 'enabled'; then
        IS_SECURE_BOOT=1
    fi
}

info "Stan początkowy:" "Initial state:"
sudo env ESP_PATH="$ESP" sbctl status || true
read_sbctl_status

if grep -i 'Vendor Keys:' <<< "$SB_STATUS" | grep -qE 'builtin-db.*builtin-db'; then
    warn "Wykryto zduplikowane wpisy builtin-db w Vendor Keys! Na płytach ASUS/Gigabyte powoduje to Secure Boot Violation." \
         "Duplicate builtin-db entries detected in Vendor Keys! On ASUS/Gigabyte boards this causes a Secure Boot Violation."
    warn "Wejdź w Setup Mode (usuń klucze w UEFI) i zarejestruj klucze ponownie bez --firmware-builtin." \
         "Re-enter Setup Mode (delete keys in UEFI) and enroll keys again without --firmware-builtin."
fi

if sudo test -f /var/lib/sbctl/keys/db/db.key || sudo test -f /usr/share/secureboot/keys/db/db.key; then
    info "Klucze sbctl już istnieją." "sbctl keys already exist."
else
    info "Tworzenie kluczy Secure Boot..." "Creating Secure Boot keys..."
    sudo env ESP_PATH="$ESP" sbctl create-keys
fi

sign_if_exists() {
    [[ -n "${1:-}" ]] || return 0
    if [[ $WITH_EAC -eq 1 ]]; then
        case "$1" in
            *vmlinuz-linux-cachyos-eac|*linux-cachyos-eac/vmlinuz|*EFI/cachyos-eac/*)
                return 0
                ;;
        esac
    fi
    if sudo test -f "$1"; then
        sudo env ESP_PATH="$ESP" sbctl sign -s "$1"
        SIGNED_COUNT=$((SIGNED_COUNT + 1))
    fi
    return 0
}

sign_bootx64_if_ours() {
    local boot_efi
    local -a boot_files
    mapfile -t boot_files < <(find_files "$ESP/EFI/BOOT" 'bootx64.efi' 1)
    for boot_efi in "${boot_files[@]}"; do
        [[ -n "$boot_efi" ]] || continue
        if [[ $WITH_EAC -eq 1 && "$MODE" == "systemd-boot" ]]; then
            continue
        fi
        if sudo grep -aqiE 'GRUB|systemd-boot|rEFInd|Limine' "$boot_efi" 2>/dev/null; then
            sign_if_exists "$boot_efi"
        fi
    done
}

esp_device_info() {
    local src pkname disk part
    src=$(findmnt -M "$ESP" -t vfat,msdos -no SOURCE 2>/dev/null | head -n1)
    [[ -n "$src" ]] || return 1
    src=$(readlink -f "$src")
    pkname=$(lsblk -no PKNAME "$src" 2>/dev/null | head -n1)
    [[ -n "$pkname" ]] || return 1
    disk="/dev/$pkname"
    if [[ -r "/sys/class/block/$(basename "$src")/partition" ]]; then
        part=$(cat "/sys/class/block/$(basename "$src")/partition")
    else
        part=$(lsblk -no PARTN "$src" 2>/dev/null | head -n1)
    fi
    [[ -b "$disk" && "$part" =~ ^[0-9]+$ ]] || return 1
    echo "$disk $part"
}

build_cmdline() {
    local c
    if [[ -s /etc/kernel/cmdline ]]; then
        c=$(grep -vE '^[[:space:]]*(#|$)' /etc/kernel/cmdline | tr '\n' ' ')
    else
        c=$(sed -E 's/(^| )BOOT_IMAGE=[^ ]*//g; s/(^| )initrd=[^ ]*//g' /proc/cmdline)
    fi
    echo "$c" | sed -E 's/[[:space:]]+/ /g; s/^ +| +$//g'
}

entry_exists() {
    efibootmgr -v 2>/dev/null | grep -qiF -- "File($1)"
}

configure_systemd_boot() {
    local f
    local -a sd_boot_files

    if [[ $WITH_EAC -eq 1 ]]; then
        sudo env ESP_PATH="$ESP" sbctl remove-file "$ESP/EFI/systemd/systemd-bootx64.efi" 2>/dev/null || true
        sudo env ESP_PATH="$ESP" sbctl remove-file "$ESP/EFI/BOOT/BOOTX64.EFI" 2>/dev/null || true
        if sudo bootctl is-installed >/dev/null 2>&1; then
            info "Aktualizacja systemd-boot podpisanego przez CachyOS..." \
                 "Updating CachyOS-signed systemd-boot..."
            sudo bootctl update || sudo bootctl install
        else
            info "Instalacja systemd-boot podpisanego przez CachyOS..." \
                 "Installing CachyOS-signed systemd-boot..."
            sudo bootctl install
        fi
        SIGNED_COUNT=$((SIGNED_COUNT + 1))
        return 0
    fi

    if ! sudo bootctl is-installed >/dev/null 2>&1; then
        info "Instalacja systemd-boot..." "Installing systemd-boot..."
        sudo bootctl install
    fi

    mapfile -t sd_boot_files < <(find_files "$ESP/EFI/systemd" 'systemd-bootx64.efi' 1)
    for f in "${sd_boot_files[@]}"; do
        sign_if_exists "$f"
    done
    sign_bootx64_if_ours

    if sudo test -f /usr/lib/systemd/boot/efi/systemd-bootx64.efi; then
        info "Podpisywanie pliku źródłowego systemd-boot dla automatycznych aktualizacji..." \
             "Signing systemd-boot source binary for automatic updates..."
        sudo env ESP_PATH="$ESP" sbctl sign -s \
            -o /usr/lib/systemd/boot/efi/systemd-bootx64.efi.signed \
            /usr/lib/systemd/boot/efi/systemd-bootx64.efi
        SIGNED_COUNT=$((SIGNED_COUNT + 1))
    fi
}

configure_grub() {
    local f grub_efi_path grub_parent
    local -a grub_files

    sudo pacman -S --needed --noconfirm grub

    grub_efi_path=$(sudo find "$ESP/EFI" -mindepth 2 -maxdepth 2 -type f -iname grubx64.efi ! -ipath "$ESP/EFI/BOOT/*" 2>/dev/null | head -n1 || true)
    if [[ -n "$grub_efi_path" ]]; then
        grub_parent="${grub_efi_path%/*}"
        GRUB_ID="${grub_parent##*/}"
    fi

    info "Instalacja GRUB na ESP ($ESP, ID: $GRUB_ID)..." "Installing GRUB on the ESP ($ESP, ID: $GRUB_ID)..."
    sudo grub-install --target=x86_64-efi --efi-directory="$ESP" \
        --bootloader-id="$GRUB_ID" --modules="tpm" --disable-shim-lock

    info "Generowanie konfiguracji GRUB..." "Generating GRUB configuration..."
    sudo grub-mkconfig -o /boot/grub/grub.cfg

    mapfile -t grub_files < <(sudo find "$ESP/EFI" -mindepth 2 -maxdepth 2 -type f -iname grubx64.efi ! -ipath "$ESP/EFI/Microsoft/*" 2>/dev/null | sort -u)
    for f in "${grub_files[@]}"; do
        sign_if_exists "$f"
    done
    sign_bootx64_if_ours
}

configure_refind() {
    local f
    local -a refind_files

    mapfile -t refind_files < <(find_files "$ESP/EFI/refind" 'refind_x64.efi' 1)
    for f in "${refind_files[@]}"; do
        sign_if_exists "$f"
    done
    sign_bootx64_if_ours
}

configure_limine() {
    local limine_defaults="/etc/default/limine"
    local limine_conf=""
    local cand line raw_path rel_path target_file hash new_line conf_hash f
    local -a limine_efis

    for cand in /boot/limine.conf "$ESP/limine.conf" "$ESP/EFI/limine/limine.conf"; do
        if sudo test -f "$cand"; then
            limine_conf="$cand"
            break
        fi
    done

    if [[ -n "$limine_conf" ]]; then
        line=$(sudo grep -E '^[[:space:]]*wallpaper:[[:space:]]*boot\(\):/' "$limine_conf" | head -n1 || true)
        if [[ -n "$line" ]]; then
            raw_path=$(printf '%s\n' "$line" | sed -E 's|^[[:space:]]*wallpaper:[[:space:]]*boot\(\):/||; s|[[:space:]]+$||')
            rel_path="${raw_path%%#*}"
            target_file=""
            if sudo test -f "/boot/$rel_path"; then
                target_file="/boot/$rel_path"
            elif sudo test -f "$ESP/$rel_path"; then
                target_file="$ESP/$rel_path"
            fi
            if [[ -n "$target_file" ]]; then
                hash=$(sudo b2sum "$target_file" | awk '{print $1}')
                if [[ -n "$hash" ]]; then
                    new_line="wallpaper: boot():/${rel_path}#${hash}"
                    if [[ "$line" != "$new_line" ]]; then
                        info "Aktualizacja sumy BLAKE2B dla tapety Limine ($rel_path) w $limine_conf..." \
                             "Updating BLAKE2B hash for Limine wallpaper ($rel_path) in $limine_conf..."
                        sudo awk -v nl="$new_line" '
                            !done && $0 ~ /^[[:space:]]*wallpaper:[[:space:]]*boot\(\):\// { print nl; done=1; next }
                            { print }
                        ' "$limine_conf" | sudo tee "${limine_conf}.tmp" >/dev/null
                        sudo mv "${limine_conf}.tmp" "$limine_conf"
                    fi
                fi
            fi
        fi
    fi

    if command -v limine-enroll-config >/dev/null 2>&1 && command -v limine-update >/dev/null 2>&1; then
        info "Konfiguracja /etc/default/limine (ENABLE_ENROLL_LIMINE_CONFIG=yes)..." \
             "Configuring /etc/default/limine (ENABLE_ENROLL_LIMINE_CONFIG=yes)..."
        if sudo test -f "$limine_defaults"; then
            if sudo grep -qE '^[[:space:]]*#?[[:space:]]*ENABLE_ENROLL_LIMINE_CONFIG=' "$limine_defaults"; then
                sudo sed -i -E 's|^[[:space:]]*#?[[:space:]]*ENABLE_ENROLL_LIMINE_CONFIG=.*|ENABLE_ENROLL_LIMINE_CONFIG=yes|' "$limine_defaults"
            else
                printf '\nENABLE_ENROLL_LIMINE_CONFIG=yes\n' | sudo tee -a "$limine_defaults" >/dev/null
            fi
        else
            printf 'ENABLE_ENROLL_LIMINE_CONFIG=yes\n' | sudo tee "$limine_defaults" >/dev/null
        fi
        info "Rejestracja sumy kontrolnej konfiguracji i podpisywanie Limine..." \
             "Enrolling config checksum and signing Limine..."
        sudo limine-enroll-config
        sudo limine-update
        SIGNED_COUNT=$((SIGNED_COUNT + 1))
        return 0
    fi

    mapfile -t limine_efis < <({
        find_files "$ESP/EFI/limine" '*.efi' 1
        find_files "$ESP/EFI/BOOT" 'bootx64.efi' 1
    } | sort -u)

    conf_hash=""
    if [[ -n "$limine_conf" ]]; then
        conf_hash=$(sudo b2sum "$limine_conf" | awk '{print $1}')
    fi

    for f in "${limine_efis[@]}"; do
        [[ -n "$f" ]] || continue
        if [[ "$f" == *"/EFI/BOOT/"* ]] && ! sudo grep -aqi 'Limine' "$f" 2>/dev/null; then
            continue
        fi
        if command -v limine >/dev/null 2>&1 && [[ -n "$conf_hash" ]]; then
            info "Rejestracja sumy BLAKE2B konfiguracji w $f..." \
                 "Enrolling BLAKE2B config checksum into $f..."
            sudo limine enroll-config "$f" "$conf_hash" || \
                warn "Nie udało się zapisać sumy konfiguracji w $f (sprawdź wersję Limine)." \
                     "Failed to enroll config checksum into $f (check Limine version)."
        fi
        sign_if_exists "$f"
    done
}

configure_efistub() {
    local esp_info disk part cmdline k name initrds loader uki ucode
    local -a ukis kernels

    if [[ "$ESP" != "/boot" ]] && compgen -G "/boot/vmlinuz-*" >/dev/null && [[ -z "$(find_files "$ESP" 'vmlinuz-*' 1)" ]]; then
        warn "Kernele leżą w /boot poza ESP - EFISTUB wymaga kernela na ESP." \
             "Kernels are in /boot outside the ESP - EFISTUB requires the kernel on the ESP."
        warn "Zamontuj ESP pod /boot lub użyj UKI." \
             "Mount the ESP at /boot or use UKI."
    fi

    esp_info=$(esp_device_info) || die "Nie udało się ustalić urządzenia partycji ESP ($ESP)." "Failed to determine the ESP partition device ($ESP)."
    read -r disk part <<< "$esp_info"
    cmdline=$(build_cmdline)
    [[ -n "$cmdline" ]] || die "Pusta linia poleceń kernela." "Empty kernel command line."
    info "Dysk ESP: $disk, partycja: $part" "ESP disk: $disk, partition: $part"
    info "Cmdline: $cmdline" "Cmdline: $cmdline"

    ucode=""
    if grep -q 'AuthenticAMD' /proc/cpuinfo 2>/dev/null; then
        sudo test -f "$ESP/amd-ucode.img" && ucode=" initrd=\\amd-ucode.img"
    elif grep -q 'GenuineIntel' /proc/cpuinfo 2>/dev/null; then
        sudo test -f "$ESP/intel-ucode.img" && ucode=" initrd=\\intel-ucode.img"
    fi

    mapfile -t ukis < <(find_files "$ESP/EFI/Linux" '*.efi' 1)
    for uki in "${ukis[@]}"; do
        loader="\\EFI\\Linux\\$(basename "$uki")"
        if entry_exists "$loader"; then
            info "Wpis dla $loader już istnieje." "Entry for $loader already exists."
            continue
        fi
        info "Tworzenie wpisu UEFI dla UKI: $loader" "Creating UEFI entry for UKI: $loader"
        sudo efibootmgr --create --disk "$disk" --part "$part" \
            --label "$LABEL ($(basename "$uki" .efi))" --loader "$loader" --quiet
    done

    mapfile -t kernels < <(find_files "$ESP" 'vmlinuz-*' 1)
    for k in "${kernels[@]}"; do
        name=${k##*/vmlinuz-}
        if [[ $WITH_EAC -eq 1 && "$name" == "linux-cachyos-eac" ]]; then
            continue
        fi
        if ! sudo test -f "$ESP/initramfs-$name.img"; then
            warn "Brak $ESP/initramfs-$name.img - pomijam $k" "Missing $ESP/initramfs-$name.img - skipping $k"
            continue
        fi
        loader="\\vmlinuz-$name"
        initrds="$ucode initrd=\\initramfs-$name.img"
        if entry_exists "$loader"; then
            info "Wpis dla $loader już istnieje." "Entry for $loader already exists."
            continue
        fi
        info "Tworzenie wpisu UEFI dla kernela: $loader" "Creating UEFI entry for kernel: $loader"
        sudo efibootmgr --create --disk "$disk" --part "$part" \
            --label "$LABEL ($name)" --loader "$loader" \
            --unicode "$cmdline$initrds" --quiet
    done
}

configure_eac_boot_entry() {
    local base_cmdline eac_cmdline ucode_line="" kernel_rel initrd_rel
    local esp_info disk part eac_loader="\\EFI\\cachyos-eac\\systemd-bootx64.efi"
    local sd_signed="/usr/lib/systemd/boot/efi/systemd-bootx64.efi.signed"

    sudo test -f "$sd_signed" || die "Brak $sd_signed (pakiet systemd-boot-cachyos-signed)." \
                                     "Missing $sd_signed (systemd-boot-cachyos-signed package)."

    sudo env ESP_PATH="$ESP" sbctl remove-file /boot/vmlinuz-linux-cachyos-eac 2>/dev/null || true
    sudo env ESP_PATH="$ESP" sbctl remove-file "$ESP/vmlinuz-linux-cachyos-eac" 2>/dev/null || true
    sudo env ESP_PATH="$ESP" sbctl remove-file "$ESP/linux-cachyos-eac/vmlinuz" 2>/dev/null || true
    sudo env ESP_PATH="$ESP" sbctl remove-file "$ESP/EFI/cachyos-eac/systemd-bootx64.efi" 2>/dev/null || true

    if [[ "$ESP" == "/boot" ]]; then
        kernel_rel="/vmlinuz-linux-cachyos-eac"
        initrd_rel="/initramfs-linux-cachyos-eac.img"
    else
        info "Kopiowanie jądra i initramfs EAC na partycję ESP ($ESP/linux-cachyos-eac)..." \
             "Copying EAC kernel and initramfs to ESP ($ESP/linux-cachyos-eac)..."
        sudo install -d -m 755 "$ESP/linux-cachyos-eac"
        sudo install -m 644 /boot/vmlinuz-linux-cachyos-eac "$ESP/linux-cachyos-eac/vmlinuz"
        sudo install -m 644 /boot/initramfs-linux-cachyos-eac.img "$ESP/linux-cachyos-eac/initramfs.img"
        kernel_rel="/linux-cachyos-eac/vmlinuz"
        initrd_rel="/linux-cachyos-eac/initramfs.img"
    fi

    if grep -q 'AuthenticAMD' /proc/cpuinfo 2>/dev/null; then
        if sudo test -f "$ESP/amd-ucode.img"; then
            ucode_line="initrd  /amd-ucode.img"
        elif sudo test -f /boot/amd-ucode.img && [[ "$ESP" != "/boot" ]]; then
            sudo install -m 644 /boot/amd-ucode.img "$ESP/linux-cachyos-eac/amd-ucode.img"
            ucode_line="initrd  /linux-cachyos-eac/amd-ucode.img"
        fi
    elif grep -q 'GenuineIntel' /proc/cpuinfo 2>/dev/null; then
        if sudo test -f "$ESP/intel-ucode.img"; then
            ucode_line="initrd  /intel-ucode.img"
        elif sudo test -f /boot/intel-ucode.img && [[ "$ESP" != "/boot" ]]; then
            sudo install -m 644 /boot/intel-ucode.img "$ESP/linux-cachyos-eac/intel-ucode.img"
            ucode_line="initrd  /linux-cachyos-eac/intel-ucode.img"
        fi
    fi

    base_cmdline=$(build_cmdline | sed -E \
        's/(^| )lockdown=[^ ]*//g; s/(^| )lsm=[^ ]*//g; s/(^| )iommu\.passthrough=[^ ]*//g; s/(^| )module\.sig_enforce=[^ ]*//g; s/(^| )sysctl\.kernel\.kexec_load_disabled=[^ ]*//g; s/[[:space:]]+/ /g; s/^ +| +$//g')
    [[ -n "$base_cmdline" ]] || die "Pusta linia poleceń kernela dla wpisu EAC." "Empty kernel command line for EAC entry."

    eac_cmdline="$base_cmdline lockdown=integrity lsm=landlock,lockdown,yama,integrity,bpf iommu.passthrough=0 module.sig_enforce=1 sysctl.kernel.kexec_load_disabled=1"
    if grep -q 'GenuineIntel' /proc/cpuinfo 2>/dev/null && ! grep -qE '(^| )intel_iommu=on( |$)' <<< "$eac_cmdline"; then
        eac_cmdline="$eac_cmdline intel_iommu=on"
    fi

    sudo install -d -m 755 "$ESP/loader/entries"
    info "Tworzenie wpisu rozruchowego EAC: $ESP/loader/entries/$EAC_ENTRY_NAME" \
         "Creating EAC boot entry: $ESP/loader/entries/$EAC_ENTRY_NAME"
    {
        echo "title   Arch Linux (CachyOS EAC)"
        echo "linux   $kernel_rel"
        [[ -n "$ucode_line" ]] && echo "$ucode_line"
        echo "initrd  $initrd_rel"
        echo "options $eac_cmdline"
    } | sudo tee "$ESP/loader/entries/$EAC_ENTRY_NAME" >/dev/null

    if [[ "$MODE" != "systemd-boot" ]]; then
        info "Instalacja CachyOS-signed systemd-boot dla EAC w $ESP/EFI/cachyos-eac/..." \
             "Installing CachyOS-signed systemd-boot for EAC in $ESP/EFI/cachyos-eac/..."
        sudo install -d -m 755 "$ESP/EFI/cachyos-eac"
        sudo install -m 644 "$sd_signed" "$ESP/EFI/cachyos-eac/systemd-bootx64.efi"

        if ! sudo test -f "$ESP/loader/loader.conf"; then
            printf 'default %s\ntimeout 0\n' "$EAC_ENTRY_NAME" | sudo tee "$ESP/loader/loader.conf" >/dev/null
        fi

        if ! entry_exists "$eac_loader"; then
            esp_info=$(esp_device_info) || die "Nie udało się ustalić urządzenia partycji ESP ($ESP)." "Failed to determine the ESP partition device ($ESP)."
            read -r disk part <<< "$esp_info"
            info "Tworzenie wpisu UEFI 'CachyOS EAC' (bez zmiany domyślnego bootloadera)..." \
                 "Creating UEFI entry 'CachyOS EAC' (keeping default bootloader unchanged)..."
            sudo efibootmgr --create-only --disk "$disk" --part "$part" \
                --label "CachyOS EAC" --loader "$eac_loader" --quiet
        fi
    fi
}

configure_fwupd() {
    local fwupd_efi="/usr/lib/fwupd/efi/fwupdx64.efi"
    local fwupd_signed="/usr/lib/fwupd/efi/fwupdx64.efi.signed"
    local fwupd_conf="/etc/fwupd/fwupd.conf"

    [[ $WITH_FWUPD -eq 1 ]] || return 0
    sudo test -f "$fwupd_efi" || return 0

    info "Podpisywanie i konfiguracja fwupd dla Secure Boot..." \
         "Signing and configuring fwupd for Secure Boot..."
    sudo env ESP_PATH="$ESP" sbctl sign -s -o "$fwupd_signed" "$fwupd_efi"
    SIGNED_COUNT=$((SIGNED_COUNT + 1))

    if sudo test -f "$fwupd_conf"; then
        if sudo grep -qE '^[[:space:]]*\[uefi_capsule\]' "$fwupd_conf"; then
            if sudo grep -qE '^[[:space:]]*#?[[:space:]]*DisableShimForSecureBoot=' "$fwupd_conf"; then
                sudo sed -i -E 's|^[[:space:]]*#?[[:space:]]*DisableShimForSecureBoot=.*|DisableShimForSecureBoot=true|' "$fwupd_conf"
            else
                sudo awk '
                    /^[[:space:]]*\[uefi_capsule\]/ { print; print "DisableShimForSecureBoot=true"; next }
                    { print }
                ' "$fwupd_conf" | sudo tee "${fwupd_conf}.tmp" >/dev/null
                sudo mv "${fwupd_conf}.tmp" "$fwupd_conf"
            fi
        else
            printf '\n[uefi_capsule]\nDisableShimForSecureBoot=true\n' | sudo tee -a "$fwupd_conf" >/dev/null
        fi
    else
        sudo mkdir -p /etc/fwupd
        printf '[uefi_capsule]\nDisableShimForSecureBoot=true\n' | sudo tee "$fwupd_conf" >/dev/null
    fi
}

case "$MODE" in
    systemd-boot) configure_systemd_boot ;;
    grub)         configure_grub ;;
    refind)       configure_refind ;;
    limine)       configure_limine ;;
    efistub)      configure_efistub ;;
esac

if [[ "$MODE" != "limine" ]]; then
    info "Podpisywanie kerneli i UKI..." "Signing kernels and UKI..."
    mapfile -t to_sign < <({
        find_files "$ESP" 'vmlinuz-*' 1
        find_files /boot 'vmlinuz-*' 1
        find_files "$ESP/EFI/Linux" '*.efi' 1
        find_files /boot/EFI/Linux '*.efi' 1
    } | sort -u)
    for f in "${to_sign[@]}"; do
        sign_if_exists "$f"
    done
fi

if [[ $WITH_EAC -eq 1 ]]; then
    configure_eac_boot_entry
fi

configure_fwupd

(( SIGNED_COUNT > 0 )) || die "Nie znaleziono żadnych plików EFI ani jąder do podpisania - przerywam przed rejestracją kluczy." \
                              "No EFI binaries or kernels found to sign - aborting before enrolling keys."

ENROLL_ARGS=()
if [[ $USE_MICROSOFT -eq 1 ]]; then
    ENROLL_ARGS+=(--microsoft)
fi

USE_BUILTIN=0
case "$FIRMWARE_BUILTIN" in
    yes) USE_BUILTIN=1 ;;
    no)  USE_BUILTIN=0 ;;
    auto)
        if [[ $IS_ASUS -eq 1 || $IS_GIGABYTE -eq 1 ]]; then
            USE_BUILTIN=0
            warn "Wykryto płytę główną ASUS/Gigabyte - pomijam --firmware-builtin, aby uniknąć błędu Secure Boot Violation." \
                 "ASUS/Gigabyte motherboard detected - omitting --firmware-builtin to avoid Secure Boot Violation."
        else
            USE_BUILTIN=1
        fi
        ;;
esac

if [[ $USE_BUILTIN -eq 1 ]]; then
    ENROLL_ARGS+=(--firmware-builtin)
fi

if [[ $WITH_EAC -eq 1 ]]; then
    ENROLL_ARGS+=(--custom)
fi

eac_ca_enrolled() {
    sudo env LC_ALL=C ESP_PATH="$ESP" sbctl list-enrolled-keys 2>/dev/null | grep -qi 'CachyOS EAC CA'
}

if [[ $IS_SETUP -eq 1 ]]; then
    info "Setup Mode aktywny - rejestracja kluczy (${ENROLL_ARGS[*]:-bez dodatkowych flag})..." \
         "Setup Mode is active - enrolling keys (${ENROLL_ARGS[*]:-no extra flags})..."
    if ! sudo env ESP_PATH="$ESP" sbctl enroll-keys "${ENROLL_ARGS[@]}"; then
        if [[ $USE_BUILTIN -eq 1 ]]; then
            warn "Firmware nie obsługuje --firmware-builtin - ponawiam rejestrację bez tej flagi..." \
                 "Firmware does not support --firmware-builtin - retrying without it..."
            FALLBACK_ARGS=()
            for a in "${ENROLL_ARGS[@]}"; do
                [[ "$a" == "--firmware-builtin" ]] || FALLBACK_ARGS+=("$a")
            done
            sudo env ESP_PATH="$ESP" sbctl enroll-keys "${FALLBACK_ARGS[@]}"
        else
            die "Nie udało się zarejestrować kluczy Secure Boot." "Failed to enroll Secure Boot keys."
        fi
    fi
elif [[ $IS_INSTALLED -eq 1 ]]; then
    if [[ $WITH_EAC -eq 1 ]]; then
        if eac_ca_enrolled; then
            info "Certyfikat CachyOS EAC CA jest już zarejestrowany w bazie db." \
                 "CachyOS EAC CA certificate is already enrolled in db."
        else
            info "Dopisuję certyfikat CachyOS EAC CA do istniejącej bazy Secure Boot (db)..." \
                 "Appending CachyOS EAC CA certificate to existing Secure Boot db..."
            sudo env ESP_PATH="$ESP" sbctl enroll-keys --append --partial db --custom --ignore-immutable
        fi
    else
        info "Klucze sbctl są już zarejestrowane - pomijam ponowną rejestrację." \
             "sbctl keys are already enrolled - skipping re-enrollment."
    fi
else
    warn "Firmware nie jest w Setup Mode - klucze nie zostały zarejestrowane." \
         "Firmware is not in Setup Mode - keys have not been enrolled."
    print_uefi_setup_mode_hints
    if (( ${#ENROLL_ARGS[@]} > 0 )); then
        warn "Po włączeniu Setup Mode uruchom ponownie ten skrypt lub wykonaj: sudo sbctl enroll-keys ${ENROLL_ARGS[*]}" \
             "After enabling Setup Mode run this script again or execute: sudo sbctl enroll-keys ${ENROLL_ARGS[*]}"
    else
        warn "Po włączeniu Setup Mode uruchom ponownie ten skrypt lub wykonaj: sudo sbctl enroll-keys" \
             "After enabling Setup Mode run this script again or execute: sudo sbctl enroll-keys"
    fi
fi

case "$MODE" in
    systemd-boot)
        sudo systemctl enable --now systemd-boot-update.service 2>/dev/null || \
            warn "Nie udało się włączyć systemd-boot-update.service." \
                 "Failed to enable systemd-boot-update.service."
        ;;
    grub)
        warn "GRUB: po aktualizacji pakietu grub uruchom ponownie ten skrypt (lub grub-install i sbctl sign-all)." \
             "GRUB: after a grub package update, run this script again (or grub-install and sbctl sign-all)."
        ;;
    refind)
        warn "rEFInd: po ręcznym uruchomieniu refind-install wykonaj 'sudo sbctl sign-all'." \
             "rEFInd: after running refind-install manually, execute 'sudo sbctl sign-all'."
        ;;
    limine)
        warn "Limine: przy Limine >= 11.2.0 po każdej zmianie limine.conf zapisz sumę BLAKE2B (limine enroll-config) i podpisz plik EFI." \
             "Limine: with Limine >= 11.2.0 re-enroll the BLAKE2B checksum (limine enroll-config) and re-sign the EFI binary after editing limine.conf."
        ;;
    efistub)
        warn "EFISTUB: dla pełnej ochrony normalnego rozruchu użyj UKI w $ESP/EFI/Linux." \
             "EFISTUB: for full protection of your normal boot use UKI in $ESP/EFI/Linux."
        ;;
esac

echo
info "Weryfikacja podpisów:" "Verifying signatures:"
sudo env ESP_PATH="$ESP" sbctl --esp "$ESP" verify || true
if [[ $WITH_EAC -eq 1 ]]; then
    warn "Uwaga: pliki linux-cachyos-eac oraz CachyOS-signed systemd-boot widoczne jako 'not signed' w sbctl verify są oczekiwane (są podpisane przez CachyOS - NIE podpisuj ich przez sbctl)." \
         "Note: linux-cachyos-eac and CachyOS-signed systemd-boot listed as 'not signed' in sbctl verify are expected (they are signed by CachyOS - do NOT sign them with sbctl)."
fi
echo
sudo env ESP_PATH="$ESP" sbctl status || true
read_sbctl_status
echo

if [[ $IS_SECURE_BOOT -eq 0 ]]; then
    if [[ $IS_INSTALLED -eq 1 ]]; then
        info "Gotowe. Zrestartuj komputer do UEFI i włącz Secure Boot." \
             "Done. Reboot into UEFI and enable Secure Boot."
        print_uefi_enable_hints
    else
        info "Klucze nie zostały jeszcze zarejestrowane. Zrestartuj komputer do UEFI, włącz Setup Mode i uruchom skrypt ponownie." \
             "Keys have not been enrolled yet. Reboot into UEFI, enable Setup Mode and run this script again."
    fi
else
    info "Gotowe. Secure Boot jest włączony." "Done. Secure Boot is enabled."
fi

if [[ "$SCRIPT_LANG" == "pl" ]]; then
    echo "  Sprawdzenie po starcie: sudo sbctl status && bootctl"
    if [[ $WITH_EAC -eq 1 ]]; then
        echo "  Jednorazowy rozruch do gry z EAC: $0 --boot-eac"
    fi
    echo "  Odzyskiwanie: wyłącz Secure Boot w UEFI."
else
    echo "  Check after boot: sudo sbctl status && bootctl"
    if [[ $WITH_EAC -eq 1 ]]; then
        echo "  One-shot boot for EAC games: $0 --boot-eac"
    fi
    echo "  Recovery: disable Secure Boot in UEFI."
fi
echo

if [[ $IS_SECURE_BOOT -eq 0 && $NO_FIRMWARE_SETUP -eq 0 ]]; then
    REBOOT_TO_FIRMWARE=1
    if [[ "$SCRIPT_LANG" == "pl" ]]; then
        RESTART_PROMPT="Czy chcesz teraz zrestartować system do ustawień UEFI? [T/N]: "
    else
        RESTART_PROMPT="Do you want to reboot into UEFI firmware settings now? [Y/N]: "
    fi
else
    REBOOT_TO_FIRMWARE=0
    if [[ "$SCRIPT_LANG" == "pl" ]]; then
        RESTART_PROMPT="Czy chcesz teraz zrestartować system? [T/N]: "
    else
        RESTART_PROMPT="Do you want to restart the system now? [Y/N]: "
    fi
fi

echo -en "${BLU}==> ${RESTART_PROMPT}${RST}"
RESTART_CHOICE=""
if [[ -r /dev/tty ]]; then
    read -r RESTART_CHOICE < /dev/tty || RESTART_CHOICE=""
else
    read -r RESTART_CHOICE || RESTART_CHOICE=""
fi
case "$RESTART_CHOICE" in
    [YyTt]*)
        DO_REBOOT=1
        ;;
esac
exit 0
