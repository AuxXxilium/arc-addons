#!/usr/bin/env bash
# shellcheck disable=SC1083,SC2054,SC2121,SC2207
#--------------------------------------------------------------------------------------------------
# Github: https://github.com/007revad/Synology_HDD_db
# Script verified at https://www.shellcheck.net/
#
# To run in task manager as root (manually or scheduled):
# /volume1/scripts/syno_hdd_db.sh  # replace /volume1/scripts/ with path to script
#
# To run in a shell (replace /volume1/scripts/ with path to script):
# sudo -i /volume1/scripts/syno_hdd_db.sh
#  or
# sudo -i /volume1/scripts/syno_hdd_db.sh -force
#--------------------------------------------------------------------------------------------------
# https://smarthdd.com/database/

# RECENT CHANGES
# Make DSM read md0 and md1 from SSD drive(s) if internal SSD and HDD are installed.
# https://github.com/007revad/Synology_HDD_db/issues/318
# https://www.techspark.de/speed-up-synology-dsm-with-hdd-ssd/
# https://raid.wiki.kernel.org/index.php/Write-mostly

# TODO
# Enable SMART Attributes button on Storage Manager
# disabled:e.healthInfoDisabled
# enabled:e.healthInfoDisabled
# /var/packages/StorageManager/target/ui/storage_panel.js


scriptver="v3.6.139"
script=Synology_HDD_db
repo="007revad/Synology_HDD_db"
scriptname=syno_hdd_db

# Check BASH variable is bash
if [ ! "$(basename "$BASH")" = bash ]; then
    echo "This is a bash script. Do not run it with $(basename "$BASH")"
    printf \\a
    exit 1
fi

# Check script is running on a Synology NAS
if ! /usr/bin/uname -a | grep -q -i synology; then
    echo "This script is NOT running on a Synology NAS!"
    echo "Copy the script to a folder on the Synology"
    echo "and run it from there."
    exit 1
fi

ding(){ 
    printf \\a
}

usage(){ 
    cat <<EOF
$script $scriptver - by 007revad

Usage: $(basename "$0") [options]

Options:
  -n, --noupdate        Prevent DSM updating the compatible drive databases
  -r, --ram             Disable memory compatibility checking (DSM 7.x only)
                        and sets max memory to the amount of installed memory
  -f, --force           Force DSM to not check drive compatibility
                        Do not use this option unless absolutely needed
  -i, --incompatible    Change incompatible drives to supported
                        Do not use this option unless absolutely needed
  -w, --wdda            Disable WD Device Analytics to prevent DSM showing
                        a false warning for WD drives that are 3 years old
                          DSM 7.2.1 and later already has WDDA disabled
  -p, --pcie            Enable creating volumes on M2 in unknown PCIe adaptor
  -e, --email           Disable colored text in output scheduler emails
  -S, --ssd=DRIVE       Enable write_mostly on internal HDDs so DSM primarily 
                        reads from internal SSDs or your specified drives
                          -S automatically sets internal SSDs as DSM preferred
                          --ssd=DRIVE requires the fast drive(s) as argument,
                          or restore as the argument to reset drives to default
                          --ssd=sata1 or --ssd=sata1,sata2 or --ssd=sda etc
                          --ssd=restore
      --restore         Undo all changes made by the script (except -S --ssd)
                        To restore all changes including write_mostly use
                          --restore --ssd=restore
  -I, --ihm             Update IronWolf Health Management to 2.5.1 to support
                        recent model IronWolf and IronWolf Pro drives.
                        For NAS with x86_64 CPUs only
                        Installs IHM on '22 series and newer models (untested)
  -h, --help            Show this help message
  -v, --version         Show the script version

EOF
    exit 0
}


scriptversion(){ 
    cat <<EOF
$script $scriptver - by 007revad

See https://github.com/$repo
EOF
    exit 0
}


# Save options used
args=("$@")

# Check for flags with getopt
if options="$(getopt -o SIabcdefghijklmnopqrstuvwxyz0123456789 -l \
    ssd:,ihm,restore,noupdate,nodbupdate,force,incompatible,ram,pcie,wdda,email,help,version -- "$@")"; then
    eval set -- "$options"
    while true; do
        case "$1" in
            -e|--email)         # Disable colour text in task scheduler emails
                color=no
                ;;
            --restore)          # Restore changes from backups
                restore=yes
                if echo "${args[@]}" | grep -q -- '--ssd=restore'; then
                    ssd_restore=yes
                fi
                #break
                ;;
            -S)                 # Enable writemostly for md0 and md1
                ssd=yes
                ;;
            --ssd)              # Enable writemostly for md0 and md1
                ssd=yes
                if [[ ${2,,} == "restore" ]]; then
                    ssd_restore=yes
                else
                    IFS=$','
                    for d in $2; do ssds_writemostly+=("${d,,}"); done
                    unset IFS
                fi
                shift
                ;;
            -n|--nodbupdate|--noupdate)  # Disable disk compatibility db updates
                nodbupdate=yes
                ;;
            -f|--force)         # Disable "support_disk_compatibility"
                force=yes
                ;;
            -i|--incompatible)  # Change incompatible drives to supported
                incompatible=yes
                ;;
            -r|--ram)           # Disable "support_memory_compatibility"
                ram=yes
                ;;
            -w|--wdda)          # Disable "support_wdda"
                wdda=no
                ;;
            -p|--pcie)          # Enable creating volumes on M2 in unknown PCIe adaptor
                forcepci=yes
                ;;
            -I|--ihm)           # Update IronWolf Health Management
                ihm=yes
                ;;
            -h|--help)          # Show usage options
                usage
                ;;
            -v|--version)       # Show script version
                scriptversion
                ;;
            --)
                shift
                break
                ;;
            *)                  # Show usage options
                echo -e "Invalid option '$1'\n"
                usage "$1"
                ;;
        esac
        shift
    done
else
    echo
    usage
fi


# Shell Colors
if [[ $color != "no" ]]; then
    #Black='\e[0;30m'   # ${Black}
    Red='\e[0;31m'      # ${Red}
    #Green='\e[0;32m'   # ${Green}
    Yellow='\e[0;33m'   # ${Yellow}
    #Blue='\e[0;34m'    # ${Blue}
    #Purple='\e[0;35m'  # ${Purple}
    Cyan='\e[0;36m'     # ${Cyan}
    #White='\e[0;37m'   # ${White}
    Error='\e[41m'      # ${Error}
    Warn='\e[47;31m'    # ${Warn}
    Off='\e[0m'         # ${Off}
else
    echo ""  # For task scheduler email readability
fi


# Check script is running as root
if [[ $( whoami ) != "root" ]]; then
    ding
    echo -e "${Error}ERROR${Off} This script must be run as sudo or root!"
    exit 1
fi

# Without a terminal - hdddb.service - keep the output in a file as well, each
# line timed: on a first boot the journal has been rotated by the time anyone
# can log in, and nobody can log in while the boot still runs. Should the run
# still be going after 150s, 30s before the unit's timeout kills it, the
# process tree goes in too, to show what it was waiting on.
if [[ ! -t 1 ]]; then
    runlog=/var/log/hdddb.log
    [[ $(stat -c %s "$runlog" 2>/dev/null || echo 0) -gt 1048576 ]] && : >"$runlog"
    exec > >(while IFS= read -r line; do printf '%(%T)T %s\n' -1 "$line"; done | tee -a "$runlog") 2>&1
    echo "--- $(basename -- "$0") $* (pid $$, up $(cut -d' ' -f1 /proc/uptime)s)"
    (
        sleep 150
        { printf '%(%T)T %s\n' -1 "--- still running after 150s:"
          ps -eo pid,etime,args --forest; } >>"$runlog"
    ) &
    watchdog=$!
    trap 'kill "$watchdog" 2>/dev/null' EXIT
fi

# Get DSM major version
dsm=$(/usr/syno/bin/synogetkeyvalue /etc.defaults/VERSION majorversion)
version="_v$dsm"

# Get DSM major and minor version
major=$(/usr/syno/bin/synogetkeyvalue /etc.defaults/VERSION majorversion)
minor=$(/usr/syno/bin/synogetkeyvalue /etc.defaults/VERSION minorversion)
dsmversion="$major$minor"

# Get Synology model
modelname=$(/usr/syno/bin/synogetkeyvalue /etc.defaults/synoinfo.conf upnpmodelname)
# Fallback for systems where upnpmodelname is unavailable
if [[ -z "$modelname" && -f /proc/sys/kernel/syno_hw_version ]]; then
    modelname=$(cat /proc/sys/kernel/syno_hw_version 2>/dev/null || echo "")
    # Check for dodgy characters after model number
    if [[ ${modelname,,} =~ 'pv10-j'$ ]]; then  # GitHub issue #10
        modelname=${modelname%??????}+          # replace last 6 chars with +
    elif [[ ${modelname} =~ '-j'$ ]]; then      # GitHub issue #2
        modelname=${modelname%??}               # remove last 2 chars
    fi
fi
# Convert model to lower case
model=${modelname,,}

# Get CPU platform_name
#platform_name=$(/usr/syno/bin/synogetkeyvalue /etc.defaults/synoinfo.conf platform_name)

# Get CPU arch
arch="$(uname -m)"


# Show script version
#echo -e "$script $scriptver\ngithub.com/$repo\n"
echo "$script $scriptver"

# Get DSM full version
productversion=$(/usr/syno/bin/synogetkeyvalue /etc.defaults/VERSION productversion)
buildphase=$(/usr/syno/bin/synogetkeyvalue /etc.defaults/VERSION buildphase)
buildnumber=$(/usr/syno/bin/synogetkeyvalue /etc.defaults/VERSION buildnumber)
smallfixnumber=$(/usr/syno/bin/synogetkeyvalue /etc.defaults/VERSION smallfixnumber)

# Show DSM full version and model
if [[ $buildphase == GM ]]; then buildphase=""; fi
if [[ $smallfixnumber -gt "0" ]]; then smallfix="-$smallfixnumber"; fi
#echo "$model $arch DSM $productversion-$buildnumber$smallfix $buildphase"
echo "$modelname $arch DSM $productversion-$buildnumber$smallfix $buildphase"


# Get StorageManager version
storagemgrver=$(/usr/syno/bin/synopkg version StorageManager)
# Show StorageManager version
if [[ $storagemgrver ]]; then echo -e "- StorageManager $storagemgrver"; fi

# Get SynoOnlinePack version
if [[ $dsmversion -gt "72" ]]; then
    # Is DSM 7.3 or later
    if [[ -f /var/packages/SynoOnlinePack_v3/INFO ]]; then
        SOPinfo="/var/packages/SynoOnlinePack_v3/INFO"
        v2="_v3"
    elif [[ -f /var/packages/SynoOnlinePack_v2/INFO ]]; then
        SOPinfo="/var/packages/SynoOnlinePack_v2/INFO"
        v2="_v2"
    else
        SOPinfo="/var/packages/SynoOnlinePack/INFO"
    fi
    if [[ -f "$SOPinfo" ]]; then
        SOPpkgver="$(/usr/syno/bin/synogetkeyvalue $SOPinfo version)"
        #echo -e "SynoOnlinePack$v2 version $SOPpkgver\n"
        echo "- SynoOnlinePack$v2 version $SOPpkgver"
    else
        echo "- SynoOnlinePack$v2 version not found"
    fi
#else
#    echo ""
fi

# Show host drive db version
if [[ -f "/var/lib/disk-compatibility/${model}_host_v7.version" ]]; then
    echo -n "- ${model}_host_v7 version "
    cat "/var/lib/disk-compatibility/${model}_host_v7.version"
    echo -e "\n"
fi
if [[ -f "/var/lib/disk-compatibility/${model}_host.version" ]]; then
    echo -n "- ${model}_host version "
    cat "/var/lib/disk-compatibility/${model}_host.version"
    echo -e "\n"
fi


# Show options used
if [[ ${#args[@]} -gt "0" ]]; then
    echo "Using options: ${args[*]}"
fi

#echo ""  # To keep output readable


# Get script location
# https://stackoverflow.com/questions/59895/
source=${BASH_SOURCE[0]}
while [ -L "$source" ]; do # Resolve $source until the file is no longer a symlink
    scriptpath=$( cd -P "$( dirname "$source" )" >/dev/null 2>&1 && pwd )
    source=$(readlink "$source")
    # If $source was a relative symlink, we need to resolve it
    # relative to the path where the symlink file was located
    [[ $source != /* ]] && source=$scriptpath/$source
done
scriptpath=$( cd -P "$( dirname "$source" )" >/dev/null 2>&1 && pwd )
scriptfile=$( basename -- "$source" )
echo "Running from: ${scriptpath}/$scriptfile"

#echo "Script location: $scriptpath"  # debug
#echo "Source: $source"               # debug
#echo "Script filename: $scriptfile"  # debug



#------------------------------------------------------------------------------
# Set file variables

if [[ -f /etc.defaults/model.dtb ]]; then  # Is device tree model
    # Get syn_hw_revision, r1 or r2 etc (or just a linefeed if not a revision)
    hwrevision=$(cat /proc/sys/kernel/syno_hw_revision)

    # If syno_hw_revision is r1 or r2 it's a real Synology,
    # and I need to edit model_rN.dtb instead of model.dtb
    if [[ $hwrevision =~ r[0-9] ]]; then
        #echo "hwrevision: $hwrevision"  # debug
        hwrev="_$hwrevision"
    fi

    dtb_file="/etc.defaults/model${hwrev}.dtb"
    dtb2_file="/etc/model${hwrev}.dtb"
    #dts_file="/etc.defaults/model${hwrev}.dts"
    dts_file="/tmp/model${hwrev}.dts"
fi

adapter_cards="/usr/syno/etc.defaults/adapter_cards.conf"
adapter_cards2="/usr/syno/etc/adapter_cards.conf"
dbpath=/var/lib/disk-compatibility/
synoinfo="/etc.defaults/synoinfo.conf"

if [[ $buildnumber -gt 64570 ]]; then
    # DSM 7.2.1 and later
    #strgmgr="/var/packages/StorageManager/target/ui/storage_panel.js"
    strgmgr="/usr/local/packages/@appstore/StorageManager/ui/storage_panel.js"
elif [[ $buildnumber -ge 42962 ]]; then
    # DSM 7.1.1 to 7.2
    strgmgr="/usr/syno/synoman/webman/modules/StorageManager/storage_panel.js"
fi
vidfile="/usr/syno/etc.defaults/pci_vendor_ids.conf"
vidfile2="/usr/syno/etc/pci_vendor_ids.conf"


set_writemostly(){
    # $1 is writemostly or -writemostly
    # $2 is sata1 or sas1 or sda etc
    local model
    # Show drive model
    model="$(xargs < /sys/block/"${2}"/device/model)"
    echo -e "${Yellow}$model${Off}"

    if [[ ${1::2} == "sd" ]]; then
        # sda etc
        # md0 DSM system partition
        if [[ -d /sys/block/md0/md/dev-"${2}"1 ]]; then
            echo "$1" > /sys/block/md0/md/dev-"${2}"1/state
            # Show setting
            echo -n "  $2 DSM partition:  "
            cat /sys/block/md0/md/dev-"${2}"1/state
        fi

        # md1 DSM swap partition
        if [[ -d /sys/block/md1/md/dev-"${2}"2 ]]; then
            echo "$1" > /sys/block/md1/md/dev-"${2}"2/state
            # Show setting
            echo -n "  $2 Swap partition: "
            cat /sys/block/md1/md/dev-"${2}"2/state
        fi
    else
        # sata1 or sas1 etc
        # md0 DSM system partition
        if [[ -d /sys/block/md0/md/dev-"${2}"p1 ]]; then
            echo "$1" > /sys/block/md0/md/dev-"${2}"p1/state
            # Show setting
            echo -n "  $2 DSM partition:  "
            cat /sys/block/md0/md/dev-"${2}"p1/state
        fi

        # md1 DSM swap partition
        if [[ -d /sys/block/md1/md/dev-"${2}"p2 ]]; then
            echo "$1" > /sys/block/md1/md/dev-"${2}"p2/state
            # Show setting
            echo -n "  $2 Swap partition: "
            cat /sys/block/md1/md/dev-"${2}"p2/state
        fi
    fi
}


#------------------------------------------------------------------------------
# Restore changes from backups

if [[ $restore == "yes" ]]; then
    readarray -t dbbakfiles < <(find "$dbpath" -maxdepth 1 \( -name "*.db.new.bak" -o -name "*.db.bak" \) ! -name "rule_*" | sort)

    echo ""
    if [[ ${#dbbakfiles[@]} -gt "0" || -f ${synoinfo}.bak ||\
        -f ${dtb_file}.bak || -f ${adapter_cards}.bak ]] ; then

        # Restore synoinfo.conf from backup
        if [[ -f ${synoinfo}.bak ]]; then
            keyvalues=("support_disk_compatibility" "support_memory_compatibility")
            keyvalues+=("mem_max_mb" "supportnvme" "support_m2_pool" "support_wdda")
            for v in "${!keyvalues[@]}"; do
                defaultval="$(/usr/syno/bin/synogetkeyvalue ${synoinfo}.bak "${keyvalues[v]}")"
                currentval="$(/usr/syno/bin/synogetkeyvalue ${synoinfo} "${keyvalues[v]}")"
                if [[ $currentval != "$defaultval" ]]; then
                    if /usr/syno/bin/synosetkeyvalue "$synoinfo" "${keyvalues[v]}" "$defaultval";
                    then
                        echo "Restored ${keyvalues[v]} = $defaultval"
                    fi
                fi
            done
        fi

        # Delete "drive_db_test_url=127.0.0.1" line (and line break) from synoinfo.conf
        sed -i "/drive_db_test_url=*/d" "$synoinfo"
        sed -i "/drive_db_test_url=*/d" /etc/synoinfo.conf

        # Restore SynoOnlinePack version
        if [[ $dsmversion -ge "73" ]]; then
            # Is DSM 7.3 or later
            if [[ -f /var/packages/SynoOnlinePack_v3/INFO ]]; then
                SOPinfo="/var/packages/SynoOnlinePack_v3/INFO"
            elif [[ -f /var/packages/SynoOnlinePack_v2/INFO ]]; then
                SOPinfo="/var/packages/SynoOnlinePack_v2/INFO"
            else
                SOPinfo="/var/packages/SynoOnlinePack/INFO"
            fi
            SOPpkgver="$(/usr/syno/bin/synogetkeyvalue $SOPinfo version)"

            # Re-enable drive db updates
            if [[ ${SOPpkgver:0:4} == "9999" ]]; then
                # Remove 9999 from version
                /usr/syno/bin/synosetkeyvalue "$SOPinfo" version "${SOPpkgver:4}"

                # Check if we re-enabled drive db auto updates
                SOPpkgver2="$(/usr/syno/bin/synogetkeyvalue $SOPinfo version)"
                if [[ ${SOPpkgver2:0:4} != "9999" ]]; then
                    echo -e "Re-enabled drive db auto updates."
                else
                    echo -e "${Error}ERROR${Off} Failed to enable drive db auto updates!"
                fi
            else
                echo -e "Drive db auto updates already enabled."
            fi
        fi

        # Restore adapter_cards.conf from backup
        # /usr/syno/etc.defaults/adapter_cards.conf
        if [[ -f ${adapter_cards}.bak ]]; then
            if cp -p "${adapter_cards}.bak" "${adapter_cards}"; then
                echo "Restored ${adapter_cards}"
            else
                restoreerr=1
                echo -e "${Error}ERROR${Off} Failed to restore ${adapter_cards}!\n"
            fi
            # /usr/syno/etc/adapter_cards.conf
            if cp -p "${adapter_cards}.bak" "${adapter_cards2}"; then
                echo -e "Restored ${adapter_cards2}"
            else
                restoreerr=1
                echo -e "${Error}ERROR${Off} Failed to restore ${adapter_cards2}!\n"
            fi

            # Make sure they don't lose E10M20-T1 network connection
            modelrplowercase=${modelname//RP/rp}
            /usr/syno/bin/set_section_key_value ${adapter_cards} E10M20-T1_sup_nic "$modelrplowercase" yes
            /usr/syno/bin/set_section_key_value ${adapter_cards2} E10M20-T1_sup_nic "$modelrplowercase" yes
        fi

        # Restore model.dtb from backup
        if [[ -f ${dtb_file}.bak ]]; then
            # /etc.default/model.dtb
            if cp -p "${dtb_file}.bak" "${dtb_file}"; then
                echo "Restored ${dtb_file}"
            else
                restoreerr=1
                echo -e "${Error}ERROR${Off} Failed to restore ${dtb_file}!\n"
            fi
            # Restore /etc/model.dtb from /etc.default/model.dtb
            if cp -p "${dtb_file}.bak" "${dtb2_file}"; then
                echo -e "Restored ${dtb2_file}"
            else
                restoreerr=1
                echo -e "${Error}ERROR${Off} Failed to restore ${dtb2_file}!\n"
            fi
        fi

        # Restore storage_panel.js from backup
        if [[ $buildnumber -gt 64570 ]]; then
            # DSM 7.2.1 and later
            strgmgrver="$(/usr/syno/bin/synopkg version StorageManager)"
        elif [[ $buildnumber -ge 42962 ]]; then
            # DSM 7.1.1 to 7.2
            strgmgrver="${buildnumber}${smallfixnumber}"
        fi
        if [[ -f "${strgmgr}.$strgmgrver" ]]; then
            if cp -p "${strgmgr}.$strgmgrver" "$strgmgr"; then
                echo "Restored $(basename -- "$strgmgr")"
            else
                restoreerr=1
                echo -e "${Error}ERROR${Off} Failed to restore $(basename -- "$strgmgr")!\n"
            fi
        else
            echo "No backup of $(basename -- "$strgmgr") found."
        fi

        echo ""
        # Restore .db files from backups
        for f in "${!dbbakfiles[@]}"; do
            replaceme="${dbbakfiles[f]%.bak}"  # Remove .bak
            if cp -p "${dbbakfiles[f]}" "$replaceme"; then
                echo "Restored $(basename -- "$replaceme")"
            else
                restoreerr=1
                echo -e "${Error}ERROR${Off} Failed to restore $(basename -- "$replaceme")!\n"
            fi
        done

        # Delete any .dbr and .db.newr files left by previous script versions
        for f in "${dbpath}"*dbr; do
            if [[ -f $f ]]; then
                rm "$f" >/dev/null
            fi
        done
        for f in "${dbpath}"*db.newr; do
            if [[ -f $f ]]; then
                rm "$f" >/dev/null
            fi
        done

        # Update .db files from Synology
        echo -e "\nUpdating .db files from Synology"
        /usr/syno/bin/syno_disk_db_update --update

        # Enable SynoMemCheck.service if disabled
        memcheck="/usr/lib/systemd/system/SynoMemCheck.service"
        if [[ $(/usr/syno/bin/synogetkeyvalue "$memcheck" ExecStart) == "/bin/true" ]]; then
            /usr/syno/bin/synosetkeyvalue "$memcheck" ExecStart /usr/syno/bin/syno_mem_check
        fi

        if [[ -z $restoreerr ]]; then
            echo -e "\nRestore successful."
        fi

        # Restore writemostly if set
        if [[ $ssd_restore == "yes" ]]; then
            # Get array of internal drives
            readarray -t internal_drives < <(/usr/syno/bin/synodisk --enum -t internal | grep 'Disk path' | cut -d"/" -f3)

            # Restore all internal drives to just in_sync
            echo -e "\nRestoring internal drive's state"
            for idrive in "${internal_drives[@]}"; do
                md0="/sys/block/md0/md/dev-"
                md1="/sys/block/md1/md/dev-"
                if [[ ${idrive::2} == "sd" ]]; then
                    # sda etc
                    # Check DSM system and swap partitions
                    if grep -q "write_mostly" "${md0}$idrive"1/state ||\
                        grep -q "write_mostly" "${md1}$idrive"2/state; then 
                        set_writemostly -writemostly "$idrive"
                    fi
                else
                    # sata1 or sas1 etc
                    # Check DSM system and swap partitions
                    if grep -q "write_mostly" "${md0}$idrive"p1/state ||\
                        grep -q "write_mostly" "${md1}$idrive"p2/state; then 
                        set_writemostly -writemostly "$idrive"
                    fi
                fi
            done
        fi

    else
        echo "Nothing to restore."
    fi
    exit
fi


#------------------------------------------------------------------------------
# Get list of installed SATA, SAS and M.2 NVMe/SATA drives,
# PCIe M.2 cards and connected Expansion Units.

vendor_from_id(){ 
    # Vendor ids missing in /usr/syno/etc.defaults/pci_vendor_ids.conf
    # $1 is vendor id
    # https://devicehunt.com/all-pci-vendors
    # https://pci-ids.ucw.cz/
    vendor=""
    case "${1,,}" in
        0x10ec) vendor=TEAMGROUP ;;
        0x025e) vendor=Solidigm ;;
        0x1458) vendor=Gigabyte ;;
        0x1462) vendor=MSI ;;
        0x196e) vendor=PNY ;;
        0x1987) vendor=Phison ;;
        0x1b1c) vendor=Corsair ;;
        0x1c5c) vendor="SK Hynix" ;;
        0x1cc4) vendor=UMIS ;;
        0x1cfa) vendor=Corsair ;;     # Memory only?
        0x1d97) vendor=SPCC/Lexar ;;  # 2 brands with same vid
        0x1dbe) vendor=ADATA ;;
        0x1e0f) vendor=KIOXIA ;;
        0x1e49) vendor=ZHITAI ;;
        0x1e4b) vendor=HS/MAXIO ;;    # 2 brands with same vid
        0x1f40) vendor=Netac ;;

        0x1bdc) vendor=Apacer;;
        0x0ed1) vendor=aigo ;;
        0x05dc) vendor=Lexar ;;
        0x1d79) vendor=Transcend;;
        *)
            # Get vendor from syno_hdd_vendor_ids.txt
            vidlist="$scriptpath/syno_hdd_vendor_ids.txt"
            if [[ -r "$vidlist" ]]; then
                val=$(/usr/syno/bin/synogetkeyvalue "$vidlist" "$1")
                if [[ -n "$val" ]]; then
                    vendor="$val"
                else
                    echo -e "\n${Yellow}WARNING${Off} No vendor found for vid $1" >&2
                    echo -e "You can add ${Cyan}$1${Off} and your drive's vendor to: " >&2
                    echo "$vidlist" >&2
                fi
            else
                echo -e "\n${Error}ERROR${OFF} $vidlist not found!" >&2
            fi
        ;;
    esac
}

set_vendor(){ 
    # Add missing vendors to /usr/syno/etc.defaults/pci_vendor_ids.conf
    if [[ $vendor ]]; then
        # DS1817+, DS1517+, RS1219+, RS818+ don't have pci_vendor_ids.conf
        if [[ "$vidfile" ]]; then
            if ! grep -q "$vid" "$vidfile"; then
                /usr/syno/bin/synosetkeyvalue "$vidfile" "${vid,,}" "$vendor"
                val=$(/usr/syno/bin/synogetkeyvalue "$vidfile" "${vid,,}")
                if [[ $val == "${vendor}" ]]; then
                    echo -e "\nAdded $vendor to pci_vendor_ids" >&2
                else
                    echo -e "\nFailed to add $vendor to pci_vendor_ids!" >&2
                fi
            fi
            if ! grep -q "$vid" "$vidfile2"; then
                /usr/syno/bin/synosetkeyvalue "$vidfile2" "${vid,,}" "$vendor"
            fi

            # Add leading 0 to short vid (change 0x5dc to 0x05dc)
            if [[ ${#vid} -eq "5" ]]; then
                vid="0x0${vid: -3}"
            fi
            if ! grep -q "$vid" "$vidfile"; then
                /usr/syno/bin/synosetkeyvalue "$vidfile" "${vid,,}" "$vendor"
            fi
            if ! grep -q "$vid" "$vidfile2"; then
                /usr/syno/bin/synosetkeyvalue "$vidfile2" "${vid,,}" "$vendor"
            fi

        fi
    fi
}

get_vid(){ 
    # $1 is /dev/nvme0n1 etc
    if [[ $1 ]]; then
        vid=$(nvme id-ctrl "$1" | grep -E ^vid | awk '{print $NF}')
        if [[ $vid ]]; then
            val=$(/usr/syno/bin/synogetkeyvalue "$vidfile" "${vid,,}")
            if [[ -z $val ]]; then
                vendor_from_id "$vid" && set_vendor
            fi
        fi
    fi
}

fixdrivemodel(){ 
    # Remove " 00Y" from end of Samsung/Lenovo SSDs  # Github issue #13
    if [[ $1 =~ MZ.*' 00Y' ]]; then
        hdmodel=$(printf "%s" "$1" | sed 's/ 00Y.*//')
    fi

    # Brands that return "BRAND <model>" and need "BRAND " removed.
    if [[ $1 =~ ^[A-Za-z]{3,7}' '.* ]]; then
        # See  Smartmontools database in /var/lib/smartmontools/drivedb.db
        hdmodel=${hdmodel#"WDC "}       # Remove "WDC " from start of model name
        hdmodel=${hdmodel#"HGST "}      # Remove "HGST " from start of model name
        hdmodel=${hdmodel#"TOSHIBA "}   # Remove "TOSHIBA " from start of model name

        # Chinese brand?
        hdmodel=${hdmodel#"HCST "}      # Remove "HCST " from start of model name. Issue #389

        # Old drive brands
        hdmodel=${hdmodel#"Hitachi "}   # Remove "Hitachi " from start of model name
        hdmodel=${hdmodel#"SAMSUNG "}   # Remove "SAMSUNG " from start of model name
        hdmodel=${hdmodel#"FUJISTU "}   # Remove "FUJISTU " from start of model name
        
        # Remove any leading spaces
        hdmodel=$(echo "$hdmodel" | sed -e 's/^[[:space:]]*//')
    elif [[ $1 =~ ^'APPLE HDD '.* ]]; then
        # Old drive brands
        hdmodel=${hdmodel#"APPLE HDD "} # Remove "APPLE HDD " from start of model name
        
        # Remove any leading spaces
        hdmodel=$(echo "$hdmodel" | sed -e 's/^[[:space:]]*//')
    fi
}

get_size_gb(){ 
    # $1 is /sys/block/sata1 or /sys/block/nvme0n1 etc
    local disk_size_gb
    #disk_size_gb=$(/usr/syno/bin/synodisk --info /dev/"$(basename -- "$1")" 2>/dev/null | grep 'Total capacity' | awk '{print int($4 * 1.073741824)}')
    # Prevent 6 TB drives getting rounded up to 6001 !!!
    disk_size_gb=$(/usr/syno/bin/synodisk --info /dev/"$(basename -- "$1")" 2>/dev/null | grep 'Total capacity' | awk '{gb = $4 * 1.073741824; printf "%d\n", int(gb / 4 + 0.5) * 4}')
    echo "$disk_size_gb"
}

getdriveinfo(){ 
    # $1 is /sys/block/sata1 etc

    # Skip USB drives
    usb=$(grep "$(basename -- "$1")" /proc/mounts | grep "[Uu][Ss][Bb]" | cut -d" " -f1-2)
    if [[ ! $usb ]]; then

        # Get drive model
        hdmodel=$(cat "$1/device/model")
        #hdmodel=$(printf "%s" "$hdmodel" | xargs)  # trim leading and trailing white space (also replaces multiple spaces in model with 1 space)
        hdmodel="$(printf "%s" "$hdmodel" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"  # trim leading and trailing white space

        # Fix dodgy model numbers
        fixdrivemodel "$hdmodel"

        # Get drive firmware version
        #fwrev=$(cat "$1/device/rev")
        #fwrev=$(printf "%s" "$fwrev" | xargs)  # trim leading and trailing white space

        device=/dev/"$(basename -- "$1")"
        #fwrev=$(/usr/syno/bin/syno_hdd_util --ssd_detect | grep "$device " | awk '{print $2}')      # GitHub issue #86, 87
        # Account for SSD drives with spaces in their model name/number
        fwrev=$(/usr/syno/bin/syno_hdd_util --ssd_detect | grep "$device " | awk '{print $(NF-3)}')  # GitHub issue #86, 87

        # Get firmware version with smartctl if $fwrev null
        # for M.2 SATA SSD and SAS drives. Github issue #407
        #
        # Bounded with timeout(1): "-d ata -T permissive" forces the ATA command
        # set at a device that may not speak it (SAS, M.2 SATA behind an adapter,
        # anything on an HBA with unclean ATA passthrough), and each such call
        # then sits in SCSI command timeouts. Unbounded, a handful of drives can
        # hold hdddb.service - and with it multi-user.target - for minutes on a
        # first boot, when DSM's caches are cold and more drives reach this path.
        # A drive that times out just keeps an empty fwrev and is skipped below,
        # which is the same outcome as smartctl failing outright.
        #
        # A SAS disk's firmware is "Revision:" in smartctl's output, not
        # "Firmware Version:" - the smartctl addon turns -d ata into -d scsi
        # for one - so both are taken, the first only: a bare grep for
        # "firmware" could match more than one line of -a.
        if [[ -z $fwrev ]]; then
            dev=/dev/"$(basename -- "$1")"
            if which timeout >/dev/null 2>&1; then
                fwrev=$(timeout 10 smartctl -a -d ata -T permissive "$dev" | grep -iE '^(Firmware Version|Revision):' | head -1 | awk '{print $NF}')
            else
                fwrev=$(smartctl -a -d ata -T permissive "$dev" | grep -iE '^(Firmware Version|Revision):' | head -1 | awk '{print $NF}')
            fi
        fi
        # Then the kernel's own record, from the INQUIRY at probe time, which
        # asks the disk nothing: for a SCSI/SAS disk it is the firmware
        # revision. Not for a disk on libata (under an ataN port), whose INQUIRY
        # carries only the last four characters of its firmware. Without this,
        # SAS disks behind an HBA or a RAID controller in JBOD mode, where -d ata
        # cannot reach them, were all skipped - and the run still said
        # "Verified", as it checks only the drives it found.
        # (Checked before the redirect: DSM's bash logs one from a missing file.)
        if [[ -z $fwrev ]] && [[ -r "$1/device/rev" ]] && ! readlink -f "$1/device" | grep -qE '/ata[0-9]+/'; then
            fwrev=$(xargs < "$1/device/rev")
        fi
        [[ -z $fwrev ]] && echo "No firmware revision for $device, skipping"

        # Get drive GB size
        size_gb=$(get_size_gb "$1")
        if [[ -n "$size_gb" ]]; then  # PR #187
            if [[ $hdmodel && $fwrev ]]; then
                if /usr/syno/bin/synodisk --enum -t cache | grep -q /dev/"$(basename -- "$1")"; then
                    # Is SATA M.2 SSD
                    nvmelist+=("${hdmodel},${fwrev},${size_gb}")
                else
                    hdlist+=("${hdmodel},${fwrev},${size_gb}")
                fi
                drivelist+=("${hdmodel}")
            fi
        fi
    fi
}

getm2info(){ 
    # $1 is /sys/block/nvme0n1 etc
    nvmemodel=$(cat "$1/device/model")
    #nvmemodel=$(printf "%s" "$nvmemodel" | xargs)  # trim leading and trailing white space (also replaces multiple spaces in model with 1 space)
    nvmemodel="$(printf "%s" "$nvmemodel" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"  # trim leading and trailing white space
    if [[ $2 == "nvme" ]]; then
        nvmefw=$(cat "$1/device/firmware_rev")
    elif [[ $2 == "nvc" ]]; then
        nvmefw=$(cat "$1/device/rev")
    fi
    #nvmefw=$(printf "%s" "$nvmefw" | xargs)  # trim leading and trailing white space (also replaces multiple spaces in model with 1 space)
    nvmefw="$(printf "%s" "$nvmefw" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"  # trim leading and trailing white space

    # Get drive GB size
    size_gb=$(get_size_gb "$1")

    if [[ $nvmemodel && $nvmefw ]]; then
        nvmelist+=("${nvmemodel},${nvmefw},${size_gb}")
        drivelist+=("${nvmemodel}")
    fi
}

getcardmodel(){ 
    # Get M.2 card model (if M.2 drives found)
    # $1 is /dev/nvme0n1 etc
    if [[ ${#nvmelist[@]} -gt "0" ]]; then
        cardmodel=$(/usr/syno/bin/synodisk --m2-card-model-get "$1")
        if [[ $cardmodel =~ M2D[0-9][0-9] ]]; then
            # M2 adaptor card
            if [[ -f "${model}_${cardmodel,,}${version}.db" ]]; then
                m2carddblist+=("${model}_${cardmodel,,}${version}.db")  # M.2 card's db file
            fi
            if [[ -f "${model}_${cardmodel,,}.db" ]]; then
                m2carddblist+=("${model}_${cardmodel,,}.db")            # M.2 card's db file
            fi
            m2cardlist+=("$cardmodel")                                  # M.2 card
        elif [[ $cardmodel =~ E[0-9][0-9]+M.+ ]]; then
            # Ethernet + M2 adaptor card
            if [[ -f "${model}_${cardmodel,,}${version}.db" ]]; then
                m2carddblist+=("${model}_${cardmodel,,}${version}.db")  # M.2 card's db file
            fi
            if [[ -f "${model}_${cardmodel,,}.db" ]]; then
                m2carddblist+=("${model}_${cardmodel,,}.db")            # M.2 card's db file
            fi
            m2cardlist+=("$cardmodel")                                  # M.2 card
        fi
    fi
}

m2_drive(){
    # $1 is nvme1 etc
    # $2 is drive type (nvme or nvc)
    if [[ $m2 != "no" ]]; then
        # Check if is NVMe or SATA M.2 SSD
        if /usr/syno/bin/synodisk --enum -t cache | grep -q /dev/"$(basename -- "$1")"; then

            if [[ $2 == "nvme" || $2 == "nvc" ]]; then
                # Fix unknown vendor id if needed. GitHub issue #161
                # "Failed to get disk vendor" from synonvme --vendor-get
                # causes "Unsupported firmware version" warning.

                # Skip for models without nvme command
                if which synonvme >/dev/null; then
                    get_vid /dev/"$(basename -- "$1")"
                fi

                # Get M2 model and firmware version
                getm2info "$1" "$2"
            fi

            # Get M.2 card model if in M.2 card
            getcardmodel /dev/"$(basename -- "$1")"

            rebootmsg=yes  # Show reboot message at end
        fi
    fi
}

# NVMe drives in drive bays (all-flash models such as the PAS7700) are DSM's
# internal data drives, not M.2 cache drives: synodisk lists them as
# internal, never as cache, so m2_drive skipped them and they never reached
# the host db. With drive rule version 3 a drive missing from the db is
# "not_in_support" and not selectable, and a storage pool cannot be made.
# They go in the host db like SATA/SAS drives instead (not in the M.2 list,
# which would also switch on M.2 pools).
is_bay_nvme(){
    # $1 is /sys/block/nvme0n1 etc
    local ctrl
    ctrl="$(basename -- "$1")"
    ctrl="${ctrl%n[0-9]*}"
    if /usr/syno/bin/synodisk --enum -t cache 2>/dev/null | grep -q "/dev/${ctrl}"; then
        return 1
    fi
    if [[ -z $internal_disks ]]; then
        internal_disks="$(/usr/syno/bin/synodisk --enum -t internal 2>/dev/null | awk '/Disk path:/ {print $NF}')"
    fi
    printf '%s\n' "$internal_disks" | grep -qx "/dev/${ctrl}"
}

getbaynvmeinfo(){
    # $1 is /sys/block/nvme0n1 etc
    local bmodel bfw bsize
    bmodel="$(sed 's/^[[:space:]]*//;s/[[:space:]]*$//' "$1/device/model")"
    bfw="$(sed 's/^[[:space:]]*//;s/[[:space:]]*$//' "$1/device/firmware_rev")"
    bsize=$(get_size_gb "$1")
    if [[ $bmodel && $bfw && $bsize ]]; then
        hdlist+=("${bmodel},${bfw},${bsize}")
        drivelist+=("${bmodel}")
    fi
}

for d in /sys/block/*; do
    # $d is /sys/block/sata1 etc
    case "$(basename -- "${d}")" in
        sd*|hd*)
            if [[ $d =~ [hs]d[a-z][a-z]?$ ]]; then
                getdriveinfo "$d"
            fi
        ;;
        sas*)
            if [[ $d =~ sas[0-9][0-9]?[0-9]?$ ]]; then
                getdriveinfo "$d"
            fi
        ;;
        sata*)
            if [[ $d =~ sata[0-9][0-9]?[0-9]?$ ]]; then
                getdriveinfo "$d"

                # In case it's a SATA M.2 SSD in device tree model NAS
                # M.2 SATA drives in M2D18 or M2S17
                m2_drive "$d"
            fi
        ;;
        nvme*)
            if [[ $d =~ nvme[0-9][0-9]?n[0-9][0-9]?$ ]]; then
                if is_bay_nvme "$d"; then
                    getbaynvmeinfo "$d"
                else
                    m2_drive "$d" "nvme"
                fi
            fi
        ;;
        nvc*)  # M.2 SATA drives (in PCIe M2D18 or M2S17 only?)
            if [[ $d =~ nvc[0-9][0-9]?$ ]]; then
                m2_drive "$d" "nvc"
            fi
        ;;
    esac
done


# Sort hdlist array into new hdds array to remove duplicates
if [[ ${#hdlist[@]} -gt "0" ]]; then
    while IFS= read -r -d '' x; do
        hdds+=("$x")
    done < <(printf "%s\0" "${hdlist[@]}" | sort -uz)        
fi

# Show hdds if hdds array isn't empty
if [[ ${#hdds[@]} -eq "0" ]]; then
    echo -e "No SATA or SAS drives found\n"
else
    echo -e "\nHDD/SSD models found: ${#hdds[@]}"
    num="0"
    while [[ $num -lt "${#hdds[@]}" ]]; do
        echo "${hdds[num]} GB"
        num=$((num +1))
    done
    echo
fi


# Sort nvmelist array into new nvmes array to remove duplicates
if [[ ${#nvmelist[@]} -gt "0" ]]; then
    while IFS= read -r -d '' x; do
        nvmes+=("$x")
    done < <(printf "%s\0" "${nvmelist[@]}" | sort -uz)        
fi

# Show nvmes if nvmes array isn't empty
if [[ $m2 != "no" ]]; then
    if [[ ${#nvmes[@]} -eq "0" ]]; then
        echo -e "No M.2 drives found\n"
    else    
        m2exists="yes"
        echo "M.2 drive models found: ${#nvmes[@]}"
        num="0"
        while [[ $num -lt "${#nvmes[@]}" ]]; do
            echo "${nvmes[num]} GB"
            num=$((num +1))
        done
        echo
    fi
fi


# Exit if no drives found
if [[ ${#hdds[@]} -eq "0" && ${#nvmes[@]} -eq "0" ]]; then
    ding
    echo -e "\n${Error}ERROR${Off} No drives found!" && exit 2
fi


# M.2 card db files
# Sort m2carddblist array into new m2carddbs array to remove duplicates
if [[ ${#m2carddblist[@]} -gt "0" ]]; then
    while IFS= read -r -d '' x; do
        m2carddbs+=("$x")
    done < <(printf "%s\0" "${m2carddblist[@]}" | sort -uz)        
fi

# M.2 cards
# Sort m2cardlist array into new m2cards array to remove duplicates
if [[ ${#m2cardlist[@]} -gt "0" ]]; then
    while IFS= read -r -d '' x; do
        m2cards+=("$x")
    done < <(printf "%s\0" "${m2cardlist[@]}" | sort -uz)        
fi

# Check m2cards array isn't empty
if [[ $m2 != "no" ]]; then
    if [[ ${#m2cards[@]} -eq "0" ]]; then
        echo -e "No M.2 PCIe cards found\n"
    else    
        echo "M.2 PCIe card models found: ${#m2cards[@]}"
        num="0"
        while [[ $num -lt "${#m2cards[@]}" ]]; do
            echo "${m2cards[num]}"
            num=$((num +1))
        done
        echo
    fi
fi


get_eunit_container_aliases(){ 
    # DSM can report one expansion unit with different model names.
    # For example, detection can return RX1217RP while the attached disks'
    # runtime container is RX1217-1 and DSM reads the rx1217 drive database.
    local ebox_info="$1"
    local runtime_root="${2:-/run/synostorage/disks}"
    local disk
    local container

    while IFS= read -r disk; do
        [[ -n $disk ]] || continue

        container=$(cat "$runtime_root/${disk##*/}/container" 2>/dev/null)
        container=$(printf "%s" "$container" | sed -E 's/-[0-9]+$//')

        if printf "%s\n" "$container" |
            grep -Eqi '^([FRD]XD?[0-9]{3,4})(rp|ii|sas)?$';
        then
            printf "%s\n" "$container"
        fi
    done < <(printf "%s\n" "$ebox_info" | awk '/Disk path:/ {print $NF}')
}


# Expansion units
ebox_conected=$(/usr/syno/bin/synodisk --enum -t ebox)
if [[ $ebox_conected ]]; then
    # Only device tree models have syno_slot_mapping
    # eSATA and InfiniBand ports both appear in syno_slot_mapping as:
    # Esata port count: 1
    # Eunit port 1 - RX1214
    if which syno_slot_mapping >/dev/null; then
        # syno_slot_mapping does not find SAS eunits
        eunitlist=($(syno_slot_mapping | grep 'Eunit port' | awk '{print $5}'))
    fi
    if [[ ${#eunitlist[@]} -eq "0" ]]; then
        # Create new /var/log/diskprediction log to ensure newly connected ebox is in latest log
        # Otherwise the new /var/log/diskprediction log is only created a midnight.
        /usr/syno/bin/syno_disk_data_collector record

        # Get list of connected expansion units (aka eunit/ebox)
        path="/var/log/diskprediction"
        # shellcheck disable=SC2012
        file=$(ls $path | tail -n1)
        eunitlist=($(grep -Eowi "([FRD]XD?[0-9]{3,4})(rp|ii|sas){0,2}" "$path/$file" | uniq))
    fi

    # Include the model name DSM uses for each expansion disk's runtime
    # container. The existing sort below removes duplicates.
    while IFS= read -r eunit_alias; do
        [[ -n $eunit_alias ]] && eunitlist+=("$eunit_alias")
    done < <(get_eunit_container_aliases "$ebox_conected")
fi

# Sort eunitlist array into new eunits array to remove duplicates
if [[ ${#eunitlist[@]} -gt "0" ]]; then
    while IFS= read -r -d '' x; do
        eunits+=("$x")
    done < <(printf "%s\0" "${eunitlist[@]}" | sort -uz)        
fi

# Check eunits array isn't empty
if [[ ${#eunits[@]} -eq "0" ]]; then
    echo -e "No Expansion Units found\n"
else    
    #eunitexists="yes"
    echo "Expansion Unit models found: ${#eunits[@]}"
    num="0"
    while [[ $num -lt "${#eunits[@]}" ]]; do
        echo "${eunits[num]}"
        num=$((num +1))
    done
    echo
fi


#------------------------------------------------------------------------------
# Check databases and add our drives if needed

# Host db files
if [[ -n "$model" ]]; then
    readarray -t db1list < <(find "$dbpath" -maxdepth 1 -name "${model}_host*.db" ! -name "rule_*" | sort)
    readarray -t db2list < <(find "$dbpath" -maxdepth 1 -name "${model}_host*.db.new" ! -name "rule_*" | sort)
else
    readarray -t db1list < <(find "$dbpath" -maxdepth 1 -name "*_host*.db" ! -name "rule_*" | sort)
    readarray -t db2list < <(find "$dbpath" -maxdepth 1 -name "*_host*.db.new" ! -name "rule_*" | sort)
fi

find_eunit_db_files(){ 
    # Match an exact expansion-unit model family while allowing Synology's
    # "_v7" and space-delimited filename suffixes. Do not let RX1217 also
    # select RX1217RP or RX1217SAS.
    local db_dir="$1"
    local extension="$2"
    local eunit
    shift 2

    for eunit in "$@"; do
        find "$db_dir" -maxdepth 1 -type f \
            \( -name "${eunit,,}${extension}" \
            -o -name "${eunit,,}_*${extension}" \
            -o -name "${eunit,,} *${extension}" \)
    done | sort -u
}


# Expansion Unit db files
readarray -t eunitdb1list < <(find_eunit_db_files "$dbpath" ".db" "${eunits[@]}")
readarray -t eunitdb2list < <(find_eunit_db_files "$dbpath" ".db.new" "${eunits[@]}")

# M.2 Card db files
for i in "${!m2cards[@]}"; do
    m2card_db1=$(find "$dbpath" -maxdepth 1 -name "*_${m2cards[i],,}*.db")
    m2card_db2=$(find "$dbpath" -maxdepth 1 -name "*_${m2cards[i],,}*.db.new")
    [[ -n "$m2card_db1" ]] && m2carddb1list+=("$m2card_db1")
    [[ -n "$m2card_db2" ]] && m2carddb2list+=("$m2card_db2")
done


if [[ ${#db1list[@]} -eq "0" ]]; then
    ding
    echo -e "${Error}ERROR 4${Off} Host db file not found!" && exit 4
fi
# Don't check .db.new as new installs don't have a .db.new file


getdbtype(){ 
    # Detect drive db type
    # Synology misspelt compatibility as compatbility
    if jq -e 'has("disk_compatbility_info")' "$1" >/dev/null 2>&1; then
        # DSM 7 drive db files have a top-level disk_compatbility_info key
        dbtype=7
    elif jq -e '.success == 1 and (.list | type == "array")' "$1" >/dev/null 2>&1; then
        # DSM 6 drive db files have success:1 and a list array
        dbtype=6
    elif [[ ! $1 =~ .*'.db.new' ]]; then
        # .db.new files are legitimately absent/empty on new installs, so only
        # warn for .db files
        if [[ ! -s "$1" ]]; then
            echo -e "${Error}ERROR${Off} $(basename -- "${1}") is 0 bytes!" >&2
        else
            echo -e "${Error}ERROR${Off} Unknown database type $(basename -- "${1}")!" >&2
        fi
        dbtype=1
    else
        dbtype=1
    fi
    #echo "db type: $dbtype" >&2  # debug
}


backupdb(){ 
    # Backup database file if needed
    local bakversion newversion fname
    [[ -z "$1" || ! -f "$1" ]] && return 1  # Don't try to backup non-existent files
    if [[ $2 == "long" ]]; then
        fname="$1"
    else
        fname=$(basename -- "${1}")
    fi

    if [[ ! -f "$1.bak" ]]; then
        # No existing backup
        if [[ $(basename "$1") == "synoinfo.conf" ]]; then
            echo "" >&2  # Formatting for stdout
        fi
        if cp -p "$1" "$1.bak"; then
            echo -e "Backed up ${fname}" >&2
            if [[ "${1##*.}" == "db" ]]; then
                # Backup db version file as well
                if [[ -f "${1%.db}.version" ]]; then
                    cp -p "${1%.db}.version" "${1%.db}.bakver"
                fi
            fi
        else
            echo -e "${Error}ERROR 5${Off} Failed to backup ${fname}!" >&2
            return 1
        fi
    elif [[ "${1##*.}" == "db" ]]; then
        # Only .db files have version files
        if [[ ! -f "${1%.db}.bakver" ]]; then
            # Existing backup has no .bakver file, create one
            if [[ -f "${1%.db}.version" ]]; then
                cp -p "${1%.db}.version" "${1%.db}.bakver"
            fi
        fi
        bakversion=$(cat "${1%.db}.bakver" 2>/dev/null)
        newversion=$(cat "${1%.db}.version" 2>/dev/null)
        if [[ "$newversion" -gt "$bakversion" ]]; then
            # Newer version db files have been installed
            if cp -p "$1" "$1.bak"; then
                echo -e "Backed up ${fname}" >&2
                # Update db version backup as well
                if [[ -f "${1%.db}.version" ]]; then
                    cp -p "${1%.db}.version" "${1%.db}.bakver"
                fi
            else
                echo -e "${Error}ERROR 5${Off} Failed to backup ${fname}!" >&2
                return 1
            fi
        fi
    fi

    # Fix permissions if needed
    local octal
    octal=$(stat -c "%a %n" "$1" | cut -d" " -f1)
    if [[ ! $octal -eq 644 ]]; then
        chmod 644 "$1"
    fi
    return 0
}


compactdb(){ 
    # Compact database file if needed
    local lines
    lines=$(wc -l "$1" | cut -d" " -f1)
    if (grep -q ': ' "$1" && grep -q ', ' "$1") || [[ $lines -gt 1 ]]; then
        # DSM 7.3 and later or pretty-print style
        cp -p "$1" "$1.tmp" && jq -c . "$1.tmp" > "$1" && chmod 644 "$1" && rm "$1.tmp"

        # Check database is now compact
        lines=$(wc -l "$1" | cut -d" " -f1)
        if (grep -q ': ' "$1" && grep -q ', ' "$1") || [[ $lines -gt 1 ]]; then
            echo -e "${Error}ERROR${Off} Failed to compact ${1##*/}!" >&2
            return 1
        else
            return 0
        fi
    fi
}


# Python based function to remove duplicates using EOF method
check_and_merge_dupes(){ 
    local file="$1"
    local count
    local i
    local array

    [[ -z "$file" ]] && { echo "ERROR No file specified"; return 1; }

    # Detect duplicate 2nd-level keys (drive models) in json (db) file
    # jq removes the duplicates so we start with an array of drive models
    readarray -t array < <(jq . "$file" | grep -e '^    "' | cut -d'"' -f2)

    # Loop through array of drives in db file checking for duplicates
    for i in "${array[@]}"; do
        # Check if more than 1 of each drive in db file
        #count=$(grep -Eo "\"$i\"" "$file" | wc -l)
        count=$(grep -Foc "$i" "$file")
        if [[ $count -gt 1 ]]; then

            # Python 3 and 2.7 compatible HERE document
            python <<EOF
from __future__ import print_function
import json
import shutil
from collections import OrderedDict
import io
import sys

file_path = "$file"
backup_path = file_path + ".tmp"

# Create a backup first
shutil.copy(file_path, backup_path)

try:
    # io.open is compatible with both Python 2 and 3
    with io.open(file_path, "r", encoding="utf-8") as f:
        data = json.load(f)

    disk_info_items = list(data["disk_compatbility_info"].items())
    merged = OrderedDict()

    for k, v in disk_info_items:
        if k not in merged:
            merged[k] = v
        else:
            # merge nested dicts (firmware entries)
            merged[k].update(v)

    data["disk_compatbility_info"] = merged

    with io.open(file_path, "w", encoding="utf-8") as f:
        # json.dump(data, f, indent=2, ensure_ascii=False)
        json.dump(data, f, separators=(',', ':'), ensure_ascii=False)

except Exception as e:
    print("Error occurred: {}".format(e))
    # Restore backup on error
    shutil.copy(backup_path, file_path)
    raise
EOF

            if [[ $count -eq 2 ]]; then
                echo "Removed 1 duplicate drive from ${file##*/}"
            else
                echo "Removed $((count -1)) duplicate drives from ${file##*/}"
            fi
            
            chmod 644 "$file"
            break
        fi
    done
}


# Backup host database file if needed
for i in "${!db1list[@]}"; do
    backupdb "${db1list[i]}" ||{
        ding
        exit 5
        }
done
for i in "${!db2list[@]}"; do
    backupdb "${db2list[i]}" ||{
        ding
        exit 5  # maybe don't exit for .db.new file
        }
done


# Compact DSM 7.3.2 database files if needed
for i in "${!db1list[@]}"; do
    compactdb "${db1list[i]}" &&\
    check_and_merge_dupes "${db1list[i]}"
done
for i in "${!db2list[@]}"; do
    compactdb "${db2list[i]}" &&\
    check_and_merge_dupes "${db2list[i]}"
done


#------------------------------------------------------------------------------
# Edit db files

editcount(){ 
    # Count drives added to host db files
    if [[ $1 =~ .*\.db$ ]]; then
        db1Edits=$((db1Edits +1))
    elif [[ $1 =~ .*\.db.new ]]; then
        db2Edits=$((db2Edits +1))
    fi
}


editdb7(){ 
    # $1 is the db file
    local dbfile="$1" tmpfile existed

    tmpfile="$(mktemp "${dbfile}.XXXXXX")" || {
        echo -e "\n${Error}ERROR${Off} Failed to create tmp file for $(basename -- "$dbfile")"
        return 1
    }

    # Was the model already in the db? Determines "Added" vs "Updated" wording
    # and whether we also need to write the "default" block.
    if jq -c -e --arg model "$hdmodel" '.disk_compatbility_info[$model]' "$dbfile" >/dev/null; then
        existed=yes
    fi

    if jq -c --arg model "$hdmodel" --arg fw "$fwrev" --argjson fwbn 1 --argjson size_gb "$size_gb" '
        def interval:
            {
                compatibility: "support",
                not_yet_rolling_status: "support",
                fw_dsm_update_status_notify: false,
                barebone_installable: true,
                barebone_installable_v2: "auto",
                smart_test_ignore: false,
                smart_attr_ignore: false
            };
        if (.disk_compatbility_info[$model] == null) then
            .disk_compatbility_info[$model] = {
                ($fw): { fw_buildnumber: $fwbn, firm_bin: "", compatibility_interval: [interval] },
                default: { size_gb: $size_gb, compatibility_interval: [interval] }
            }
        else
            .disk_compatbility_info[$model][$fw] = { fw_buildnumber: $fwbn, firm_bin: "", compatibility_interval: [interval] }
        end
    ' "$dbfile" > "$tmpfile"; then

        if jq -c -e --arg hdmodel "$hdmodel" --arg fwrev "$fwrev" \
            '.disk_compatbility_info[$hdmodel] | has($fwrev)' "$tmpfile" > /dev/null; then
            if mv "$tmpfile" "$dbfile"; then
                chmod 644 "$dbfile"
                if [[ $existed == "yes" ]]; then
                    echo -e "Updated ${Yellow}$hdmodel ($fwrev)${Off} in ${Cyan}$(basename -- "$dbfile")${Off}"
                else
                    echo -e "Added ${Yellow}$hdmodel ($fwrev)${Off} to ${Cyan}$(basename -- "$dbfile")${Off}"
                    editcount "$dbfile"
                fi
            else
                echo -e "\n${Error}ERROR${Off} Failed to save $(basename -- "$dbfile")"
                rm -f "$tmpfile"
            fi
        else
            echo -e "\n${Error}ERROR${Off} Failed to add $hdmodel ($fwrev) to $(basename -- "$dbfile")"
            rm -f "$tmpfile"
        fi
    else
        echo -e "\n${Error}ERROR${Off} jq failed editing $(basename -- "$dbfile")"
        rm -f "$tmpfile"
    fi
}


updatedb(){ 
    hdmodel=$(printf "%s" "$1" | cut -d"," -f 1)
    fwrev=$(printf "%s" "$1" | cut -d"," -f 2)
    size_gb=$(printf "%s" "$1" | cut -d"," -f 3)

    # Check if db file is new or old style
    getdbtype "$2"

    if [[ $dbtype -gt "6" ]]; then
        # db type 7 used from DSM 7.1 and later
        if jq -c -e --arg hdmodel "$hdmodel" --arg fwrev "$fwrev" \
            '.disk_compatbility_info[$hdmodel] | has($fwrev)' "$2" > /dev/null; then

            # Entry exists. Check it has fw_buildnumber (added by the #585 fix).
            # Entries written by older script versions may be missing it, which
            # stops synostgdisk generating compatibility_action for that disk. Issue #598
            #
            # And firm_bin beside it: every firmware node Synology ships has
            # both, and with fw_buildnumber alone synostgdisk logs "Invalid json
            # format" and "Fail to get tmp firmware node" for the disk on every
            # check - dozens of lines each boot. Empty, so there is no firmware
            # file to offer as an update.
            if jq -c -e --arg hdmodel "$hdmodel" --arg fwrev "$fwrev" \
                '.disk_compatbility_info[$hdmodel][$fwrev] | (has("fw_buildnumber") and has("firm_bin")) | not' \
                "$2" > /dev/null; then
                backfill_fw_buildnumber "$hdmodel" "$fwrev" "$2"
            else
                echo -e "${Yellow}$hdmodel ($fwrev)${Off} already exists in ${Cyan}$(basename -- "$2")${Off}" >&2
            fi
        else
            editdb7 "$2"
        fi

        # Edit existing drives in db with compatibility:unverified  # Issue #224
        if grep -q 'unverified' "$2"; then
            sed -i 's/unverified/support/g' "$2"
            if ! grep -q 'unverified' "$2"; then
                echo -e "Edited unverified drives in ${Cyan}$(basename -- "$2")${Off}" >&2
            fi
        fi

        # Edit existing drives in db with compatibility:not_support
        if [[ $incompatible == "yes" ]]; then
            if grep -q 'not_support' "$2"; then
                sed -i 's/not_support/support/g' "$2"
                if ! grep -q 'not_support' "$2"; then
                    echo -e "Edited incompatible drives in ${Cyan}$(basename -- "$2")${Off}" >&2
                fi
            fi
        fi

    elif [[ $dbtype -eq "6" ]]; then
        # db type 6 used up to DSM 7.0.1
        local hdmodel_sed
        hdmodel_sed="${hdmodel//\"/\\\"}"   # escape " for sed/JSON
        hdmodel_sed="${hdmodel_sed//\//\\/}"  # escape / for sed

        if grep -q "$hdmodel" "$2"; then
            echo -e "${Yellow}$hdmodel${Off} already exists in ${Cyan}$(basename -- "$2")${Off}" >&2
        else
            # example:
            # {"model":"WD60EFRX-68MYMN1","firmware":"82.00A82","rec_intvl":[1]},
            # Don't need to add firmware version?
            #string="{\"model\":\"${hdmodel}\",\"firmware\":\"${fwrev}\",\"rec_intvl\":\[1\]},"
            #string="{\"model\":\"${hdmodel}\",\"firmware\":\"\",\"rec_intvl\":\[1\]},"
            string="{\"model\":\"${hdmodel_sed}\",\"firmware\":\"\",\"rec_intvl\":\[1\]},"
            # {"success":1,"list":[
            startstring="{\"success\":1,\"list\":\["
            # example:
            # {"success":1,"list":[{"model":"WD60EFRX-68MYMN1","firmware":"82.00A82","rec_intvl":[1]},
            #if sed -i "s/$startstring/$startstring$string/" "$2"; then
            #if sed -i "s/${startstring//\//\\/}/${startstring//\//\\/}$string/" "$2"; then
            if sed -i "s/$startstring/$startstring${string//\//\\/}/" "$2"; then
                echo -e "Added ${Yellow}$hdmodel$ ($fwrev)${Off} to ${Cyan}$(basename -- "$2")${Off}"
            else
                ding
                echo -e "\n${Error}ERROR 8${Off} Failed to update $(basename -- "$2")${Off}" >&2
                exit 8
            fi
        fi
    fi
}


backfill_fw_buildnumber(){ 
    # $1 hdmodel, $2 fwrev, $3 db file
    local dbfile="$3" tmpfile
    tmpfile="$(mktemp "${dbfile}.XXXXXX")" || {
        echo -e "\n${Error}ERROR${Off} Failed to create tmp file for $(basename -- "$dbfile")"
        return 1
    }
    if jq -c --arg model "$1" --arg fw "$2" --argjson fwbn 1 \
        '.disk_compatbility_info[$model][$fw].fw_buildnumber //= $fwbn
         | .disk_compatbility_info[$model][$fw].firm_bin //= ""' \
        "$dbfile" > "$tmpfile" && mv "$tmpfile" "$dbfile"; then
        chmod 644 "$dbfile"
        echo -e "Updated ${Yellow}$1 ($2)${Off} in ${Cyan}$(basename -- "$dbfile")${Off} (added missing fw_buildnumber/firm_bin)"
    else
        echo -e "\n${Error}ERROR${Off} Failed to backfill fw_buildnumber for $1 ($2) in $(basename -- "$dbfile")"
        rm -f "$tmpfile"
    fi
}


# Fix "size_gb": 6001, for 6 TB drives caused by v3.5.104 to v3.6.126
if [[ "${#db1list[@]}" -gt "0" ]]; then
    for i in "${!db1list[@]}"; do
        sed -i 's/"size_gb": 6001/"size_gb": 6000/g' "${db1list[i]}"
        sed -i 's/"size_gb":6001/"size_gb":6000/g' "${db1list[i]}"
    done
fi
if [[ "${#db2list[@]}" -gt "0" ]]; then
    for i in "${!db2list[@]}"; do
        sed -i 's/"size_gb": 6001/"size_gb": 6000/g' "${db2list[i]}"
        sed -i 's/"size_gb":6001/"size_gb":6000/g' "${db2list[i]}"
    done
fi

# Fix ,, instead of , bug caused by v3.3.75
if [[ "${#db1list[@]}" -gt "0" ]]; then
    for i in "${!db1list[@]}"; do
        sed -i "s/,,/,/" "${db1list[i]}"
    done
fi
if [[ "${#db2list[@]}" -gt "0" ]]; then
    for i in "${!db2list[@]}"; do
        sed -i "s/,,/,/" "${db2list[i]}"
    done
fi

# Wrapped so the verify step at the end can re-run it if the db edits did not
# land. Safe to repeat: backupdb skips when a .bak already exists, updatedb
# takes its "already exists" branch, and the sed edits are search-and-replace.
patch_drive_dbs(){

# HDDs and SATA SSDs
num="0"
while [[ $num -lt "${#hdds[@]}" ]]; do
    for i in "${!db1list[@]}"; do
        updatedb "${hdds[$num]}" "${db1list[i]}"
    done
    for i in "${!db2list[@]}"; do
        updatedb "${hdds[$num]}" "${db2list[i]}"
    done

    #------------------------------------------------
    # Expansion Units
    for i in "${!eunitdb1list[@]}"; do
        backupdb "${eunitdb1list[i]}" &&\
            compactdb "${eunitdb1list[i]}" &&\
            check_and_merge_dupes "${eunitdb1list[i]}" &&\
            updatedb "${hdds[$num]}" "${eunitdb1list[i]}"
    done
    for i in "${!eunitdb2list[@]}"; do
        backupdb "${eunitdb2list[i]}" &&\
            compactdb "${eunitdb2list[i]}" &&\
            check_and_merge_dupes "${eunitdb2list[i]}" &&\
            updatedb "${hdds[$num]}" "${eunitdb2list[i]}"
    done
    #------------------------------------------------

    num=$((num +1))
done

# M.2 NVMe/SATA drives
num="0"
while [[ $num -lt "${#nvmes[@]}" ]]; do
    for i in "${!db1list[@]}"; do
        updatedb "${nvmes[$num]}" "${db1list[i]}"
    done
    for i in "${!db2list[@]}"; do
        updatedb "${nvmes[$num]}" "${db2list[i]}"
    done

    #------------------------------------------------
    # M.2 adaptor cards
    for i in "${!m2carddb1list[@]}"; do
        backupdb "${m2carddb1list[i]}" &&\
            compactdb "${m2carddb1list[i]}" &&\
            check_and_merge_dupes "${m2carddb1list[i]}" &&\
            updatedb "${nvmes[$num]}" "${m2carddb1list[i]}"
    done
    for i in "${!m2carddb2list[@]}"; do
        backupdb "${m2carddb2list[i]}" &&\
            compactdb "${m2carddb2list[i]}" &&\
            check_and_merge_dupes "${m2carddb2list[i]}" &&\
            updatedb "${nvmes[$num]}" "${m2carddb2list[i]}"
    done
    #------------------------------------------------

    num=$((num +1))
done

}

patch_drive_dbs


#------------------------------------------------------------------------------
# Enable unsupported Synology M2 PCIe cards

enable_card(){ 
    # $1 is the file
    # $2 is the section
    # $3 is the card model and mode
    if [[ -f $1 && -n $2 && -n $3 ]]; then
        backupdb "$adapter_cards" long
        backupdb "$adapter_cards2" long

        # Check if section exists
        if ! grep -q '^\['"$2"'\]$' "$1"; then
            echo -e "Section [$2] not found in $(basename -- "$1")!" >&2
            return
        fi
        # Check if already enabled
        #
        # No idea if "cat /proc/sys/kernel/syno_hw_version" returns upper or lower case RP
        # "/usr/syno/etc.defaults/adapter_cards.conf" uses lower case rp but upper case RS
        # So we'll convert RP to rp when needed.
        #
        modelrplowercase=${modelname//RP/rp}
        val=$(/usr/syno/bin/get_section_key_value "$1" "$2" "$modelrplowercase")
        if [[ $val != "yes" ]]; then
            # /usr/syno/etc.defaults/adapter_cards.conf
            if /usr/syno/bin/set_section_key_value "$1" "$2" "$modelrplowercase" yes; then
                # /usr/syno/etc/adapter_cards.conf
                /usr/syno/bin/set_section_key_value "$adapter_cards2" "$2" "$modelrplowercase" yes
                echo -e "Enabled ${Yellow}$3${Off} for ${Cyan}$modelname${Off}" >&2
                rebootmsg=yes
            else
                echo -e "${Error}ERROR 9${Off} Failed to enable $3 for ${modelname}!" >&2
            fi
        else
            echo -e "${Yellow}$3${Off} already enabled for ${Cyan}$modelname${Off}" >&2
        fi
    fi
}

dts_m2_card(){ 
# $1 is the card model
# $2 is the dts file

# Remove last }; so we can append to dts file
sed -i '/^};/d' "$2"

# Append PCIe M.2 card node to dts file
if [[ $1 == E10M20-T1 || $1 == M2D20 ]]; then
    cat >> "$2" <<EOM2D

	$1 {
		compatible = "Synology";
		model = "synology_${1,,}";
		power_limit = "14.85,14.85";

		m2_card@1 {

			nvme {
				pcie_postfix = "00.0,08.0,00.0";
				port_type = "ssdcache";
			};
		};

		m2_card@2 {

			nvme {
				pcie_postfix = "00.0,04.0,00.0";
				port_type = "ssdcache";
			};
		};
	};
};
EOM2D

elif [[ $1 == M2D18 ]]; then
    cat >> "$2" <<EOM2D18

	M2D18 {
		compatible = "Synology";
		model = "synology_m2d18";
		power_limit = "9.9,9.9";

		m2_card@1 {

			ahci {
				pcie_postfix = "00.0,03.0,00.0";
				ata_port = <0x00>;
			};

			nvme {
				pcie_postfix = "00.0,04.0,00.0";
				port_type = "ssdcache";
			};
		};

		m2_card@2 {

			ahci {
				pcie_postfix = "00.0,03.0,00.0";
				ata_port = <0x01>;
			};

			nvme {
				pcie_postfix = "00.0,05.0,00.0";
				port_type = "ssdcache";
			};
		};
	};
};
EOM2D18

elif [[ $1 == M2D17 ]]; then
    cat >> "$2" <<EOM2D17

	M2D17 {
		compatible = "Synology";
		model = "synology_m2d17";
		power_limit = "9.9,9.9";

		m2_card@1 {

			ahci {
				pcie_postfix = "00.0,03.0,00.0";
				ata_port = <0x00>;
			};
		};

		m2_card@2 {

			ahci {
				pcie_postfix = "00.0,03.0,00.0";
				ata_port = <0x01>;
			};
		};
	};
};
EOM2D17

fi
}

is_schedule_running(){ 
    # $1 is script's filename. e.g. syno_hdd_db.sh etc
    local file="/usr/syno/etc/esynoscheduler/esynoscheduler.db"
    local rows offset task status pid result

    # Get number of rows in database
    rows=$(sqlite3 "${file}" <<ECNT
SELECT COUNT(*) from task;
.quit
ECNT
)
    # Check if script is running from task scheduler
    offset="0"
    while [[ $rows != "$offset" ]]; do
        task=$(sqlite3 "$file" "SELECT operation FROM task WHERE rowid = (SELECT rowid FROM task LIMIT 1 OFFSET ${offset});")
        if echo "$task" | grep -q "$1"; then
            status=$(sqlite3 "$file" "SELECT status FROM task WHERE rowid = (SELECT rowid FROM task LIMIT 1 OFFSET ${offset});")
            pid=$(echo "$status" | cut -d"[" -f2 | cut -d"]" -f1)
            if [[ $pid -gt "0" ]]; then
                result=$((result +pid))
            fi
        fi
        offset=$((offset +1))
    done
    [ -n "$result" ] || return 1
}

install_binfile(){
    # install_binfile <file> <file-url> <destination> <chmod> <bundled-path> <hash>
    # example:
    #  file_url="https://raw.githubusercontent.com/${repo}/main/bin/dtc"
    #  install_binfile dtc "$file_url" /usr/bin/dtc a+x bin/dtc
    #
    # Returns non-zero if the binary could not be installed. It never exits: the
    # callers install optional helpers (dtc, dhm_tool) long after the drive database
    # patching is done, and each re-checks for its binary and reports its own error,
    # so a missing download must not take the whole script - and with it the hdddb
    # service - down with it.

    if [[ -f "${scriptpath}/$5" ]]; then
        binfile="${scriptpath}/$5"
        echo -e "\nInstalling ${1}"
    elif [[ -f "${scriptpath}/$(basename -- "$5")" ]]; then
        binfile="${scriptpath}/$(basename -- "$5")"
        echo -e "\nInstalling ${1}"
    else
        # Download binfile
        if [[ $autoupdate == "yes" ]]; then
            reply=y
        elif is_schedule_running "$(basename -- "$0")"; then
            reply=y
        elif [[ ! -t 0 ]]; then
            # No terminal to prompt on (systemd unit, cron, piped input). read would
            # hit EOF immediately and fall through with an empty reply, so decline
            # deliberately instead of appearing to have asked.
            echo -e "\nNeed to download ${1}, but there is no terminal to ask on - skipping."
            reply=n
        else
            echo -e "\nNeed to download ${1}"
            echo -e "${Cyan}Do you want to download ${1}?${Off} [y/n]"
            read -r -t 30 reply
        fi
        if [[ ${reply,,} == "y" ]]; then
            echo -e "\nDownloading ${1}"
            if ! curl -fL --proto '=https' --proto-redir '=https' -m 30 --connect-timeout 5 "$2" -o "/tmp/$1"; then
                echo -e "${Error}ERROR${Off} Failed to download ${1}!"
                return 1
            fi
            binfile="/tmp/${1}"

            printf "Downloaded md5: "
            md5sum -b "$binfile" | awk '{print $1}'

            md5=$(md5sum -b "$binfile" | awk '{print $1}')
            if [[ $md5 != "$6" ]]; then
                echo "Expected md5:   $6"
                echo -e "${Error}ERROR${Off} Downloaded $1 md5 hash does not match!"
                return 1
            fi
        else
            echo -e "${Error}ERROR${Off} ${1} is not installed!"
            return 1
        fi
    fi

    # Set binfile executable
    chmod "$4" "$binfile" || return 1

    # Copy binfile to destination
    cp -p "$binfile" "$3" || return 1
}

edit_modeldtb(){ 
    # $1 is E10M20-T1 or M2D20 or M2D18 or M2D17
    if [[ -f /etc.defaults/model.dtb ]]; then  # Is device tree model
        # Check if dtc exists and is executable
        if [[ ! -x $(which dtc) ]]; then
            md5hash="01381dabbe86e13a2f4a8017b5552918"
            branch="main"
            file_url="https://raw.githubusercontent.com/${repo}/${branch}/bin/dtc"
            # install_binfile <file> <file-url> <destination> <chmod> <bundled-path> <hash>
            install_binfile dtc "$file_url" /usr/sbin/dtc "a+x" bin/dtc "$md5hash"
        fi

        # Check again if dtc exists and is executable
        if [[ -x /usr/sbin/dtc ]]; then

            # Backup model.dtb
            backupdb "$dtb_file" long

            # Output model.dtb to model.dts
            dtc -q -I dtb -O dts -o "$dts_file" "$dtb_file"  # -q Suppress warnings
            chmod 644 "$dts_file"

            # Edit model.dts
            for c in "${cards[@]}"; do
                # Edit model.dts if needed
                if ! grep -q "$c" "$dtb_file"; then
                    dts_m2_card "$c" "$dts_file"
                    echo -e "Added ${Yellow}$c${Off} to ${Cyan}model${hwrev}.dtb${Off}" >&2
                else
                    echo -e "${Yellow}$c${Off} already exists in ${Cyan}model${hwrev}.dtb${Off}" >&2
                fi
            done

            # Compile model.dts to model.dtb
            dtc -q -I dts -O dtb -o "$dtb_file" "$dts_file"  # -q Suppress warnings

            # Set owner and permissions for model.dtb
            chmod a+r "$dtb_file"
            chown root:root "$dtb_file"
            cp -pu "$dtb_file" "$dtb2_file"  # Copy dtb file to /etc
            rebootmsg=yes
        else
            echo -e "${Error}ERROR${Off} Missing /usr/sbin/dtc or not executable!" >&2
        fi
    fi
}


for c in "${m2cards[@]}"; do
    case "$c" in
        E10M20-T1)
            echo ""
            enable_card "$adapter_cards" E10M20-T1_sup_nic "E10M20-T1 NIC"
            enable_card "$adapter_cards" E10M20-T1_sup_nvme "E10M20-T1 NVMe"
            #enable_card "$adapter_cards" E10M20-T1_sup_sata "E10M20-T1 SATA"
            cards=(E10M20-T1) && edit_modeldtb
        ;;
        M2D20)
            echo ""
            enable_card "$adapter_cards" M2D20_sup_nvme "M2D20 NVMe"
            cards=(M2D20) && edit_modeldtb
        ;;
        M2D18)
            echo ""
            enable_card "$adapter_cards" M2D18_sup_nvme "M2D18 NVMe"
            enable_card "$adapter_cards" M2D18_sup_sata "M2D18 SATA"
            cards=(M2D18) && edit_modeldtb
        ;;
        M2D17)
            echo ""
            enable_card "$adapter_cards" M2D17_sup_sata "M2D17 SATA"
            cards=(M2D17) && edit_modeldtb
        ;;
        *)
            echo "Unknown M2 card type: $c"
        ;;
    esac
done


#------------------------------------------------------------------------------
# Set or restore writemostly

if [[ $ssd == "yes" ]]; then
    # Get array of internal drives
    readarray -t internal_drives < <(/usr/syno/bin/synodisk --enum -t internal | grep 'Disk path' | cut -d"/" -f3)

    if [[ $ssd_restore == "yes" ]]; then
        # Restore all internal drives to just in_sync
        echo -e "\nRestoring internal drive's state"
        for idrive in "${internal_drives[@]}"; do
            #if ! grep -q "write_mostly"; then 
                set_writemostly -writemostly "$idrive"
            #fi
        done

    elif [[ ${#ssds_writemostly[@]} -gt "0" ]]; then
        # User specified their fast drive(s)
        echo -e "\nSetting slow internal HDDs state to write_mostly"
        for idrive in "${internal_drives[@]}"; do
            if [[ ! ${ssds_writemostly[*]} =~ $idrive ]]; then
                set_writemostly writemostly "$idrive"
            fi
        done

    else
        # Get list of internal HDDs and qty of SSDs
        internal_ssd_qty="0"
        for idrive in "${internal_drives[@]}"; do
            if /usr/syno/bin/synodisk --isssd /dev/"${idrive:?}" >/dev/null; then
                # exit code 0 = is not SSD
                # exit code 1 = is SSD

                # Add internal HDDs to array
                internal_hdds+=("$idrive")
            else
                # Count number of internal 2.5 inch SSDs
                internal_ssd_qty=$((internal_ssd_qty +1))
            fi
        done

        # Set HDDs to writemostly if there's also internal SSDs
        if [[ $internal_ssd_qty -gt "0" && ${#internal_hdds[@]} -gt "0" ]]; then
            # There are internal SSDs and HDDs
            echo -e "\nSetting internal HDDs state to write_mostly"
            for idrive in "${internal_hdds[@]}"; do
                set_writemostly writemostly "$idrive"
            done
        fi
    fi
fi


#------------------------------------------------------------------------------
# Edit /etc.defaults/synoinfo.conf

# Backup synoinfo.conf if needed
backupdb "$synoinfo" ||{
    ding
    exit 9
}

if [[ $force == "yes" ]]; then
    sdc=support_disk_compatibility
    setting="$(/usr/syno/bin/synogetkeyvalue "$synoinfo" $sdc)"
    settingbak="$(/usr/syno/bin/synogetkeyvalue "${synoinfo}.bak" $sdc)"

    if [[ -z $settingbak ]]; then
        /usr/syno/bin/synosetkeyvalue "${synoinfo}.bak" "$sdc" "$setting"
    fi

    if [[ $setting == "yes" ]]; then
        for f in "$synoinfo" /etc/synoinfo.conf; do
            [[ -f "$f" ]] && /usr/syno/bin/synosetkeyvalue "$f" "$sdc" "no"
        done
        setting="$(/usr/syno/bin/synogetkeyvalue "$synoinfo" $sdc)"
        if [[ $setting == "no" ]]; then
            echo -e "\nDisabled support disk compatibility."
        else
            echo -e "\n${Error}ERROR${Off} Failed to disable support disk compatibility!"
        fi
    else
        echo -e "\nSupport disk compatibility already disabled."
    fi
else
    sdc=support_disk_compatibility
    setting="$(/usr/syno/bin/synogetkeyvalue "$synoinfo" $sdc)"
    settingbak="$(/usr/syno/bin/synogetkeyvalue "${synoinfo}.bak" $sdc)"

    if [[ -z $settingbak ]]; then
        /usr/syno/bin/synosetkeyvalue "${synoinfo}.bak" "$sdc" "$setting"
    fi

    if [[ $setting == "no" ]]; then
        for f in "$synoinfo" /etc/synoinfo.conf; do
            [[ -f "$f" ]] && /usr/syno/bin/synosetkeyvalue "$f" "$sdc" "yes"
        done
        setting="$(/usr/syno/bin/synogetkeyvalue "$synoinfo" $sdc)"
        if [[ $setting == "yes" ]]; then
            echo -e "\nEnabled support disk compatibility."
        else
            echo -e "\n${Error}ERROR${Off} Failed to enable support disk compatibility!"
        fi
    else
        echo -e "\nSupport disk compatibility already enabled."
    fi
fi

# Optionally disable memory compatibility warnings
smc=support_memory_compatibility
setting="$(/usr/syno/bin/synogetkeyvalue $synoinfo $smc)"
settingbak="$(/usr/syno/bin/synogetkeyvalue $synoinfo.bak $smc)"

if [[ -z $settingbak || -z $setting ]]; then
    # For older models that don't use "support_memory_compatibility"
    memcheck="/usr/lib/systemd/system/SynoMemCheck.service"
    memcheck_value="$(/usr/syno/bin/synosetkeyvalue "$memcheck" ExecStart)"
    if [[ $ram == "yes" ]]; then
        if [[ $memcheck_value == "/usr/syno/bin/syno_mem_check" ]]; then
            # Disable SynoMemCheck.service
            /usr/syno/bin/synosetkeyvalue "$memcheck" ExecStart /bin/true
            memcheck_value="$(/usr/syno/bin/synosetkeyvalue "$memcheck" ExecStart)"
            if [[ $memcheck_value == "/bin/true" ]]; then
                echo -e "\nDisabled SynoMemCheck memory compatibility."
            fi
        elif [[ $memcheck_value == "/bin/true" ]]; then
            echo -e "\nSynoMemCheck memory compatibility already disabled."
        fi
    else
        if [[ $memcheck_value == "/bin/true" ]]; then
            # Enable SynoMemCheck.service
            /usr/syno/bin/synosetkeyvalue "$memcheck" ExecStart /usr/syno/bin/syno_mem_check
            memcheck_value="$(/usr/syno/bin/synosetkeyvalue "$memcheck" ExecStart)"
            if [[ $memcheck_value == "/usr/syno/bin/syno_mem_check" ]]; then
                echo -e "\nRe-enabled SynoMemCheck memory compatibility."
            fi
        elif [[ $memcheck_value == "/usr/syno/bin/syno_mem_check" ]]; then
            echo -e "\nSynoMemCheck memory compatibility already enabled."
        fi
    fi
else
    # Disable "support_memory_compatibility" (not for older models)
    if [[ $ram == "yes" ]]; then
        if [[ $setting == "yes" ]]; then
            # Disable support_memory_compatibility
            /usr/syno/bin/synosetkeyvalue "$synoinfo" "$smc" "no"
            setting="$(/usr/syno/bin/synogetkeyvalue "$synoinfo" $smc)"
            if [[ $setting == "no" ]]; then
                echo -e "\nDisabled support memory compatibility."
            fi
        elif [[ $setting == "no" ]]; then
            echo -e "\nSupport memory compatibility already disabled."
        fi
    else
        if [[ $setting == "no" ]]; then
            # Enable support_memory_compatibility
            /usr/syno/bin/synosetkeyvalue "$synoinfo" "$smc" "yes"
            setting="$(/usr/syno/bin/synogetkeyvalue "$synoinfo" $smc)"
            if [[ $setting == "yes" ]]; then
                echo -e "\nRe-enabled support memory compatibility."
            fi
        elif [[ $setting == "yes" ]]; then
            echo -e "\nSupport memory compatibility already enabled."
        fi
    fi
fi

# Optionally set mem_max_mb to the amount of installed memory
if [[ $ram == "yes" && -f /usr/sbin/dmidecode ]]; then
    # Get total amount of installed memory
    #IFS=$'\n' read -r -d '' -a array < <(dmidecode -t memory | grep "[Ss]ize")  # GitHub issue #86, 87
    IFS=$'\n' read -r -d '' -a array < <(dmidecode -t memory |\
        grep -E "[Ss]ize: [0-9]+ [MG]{1}[B]{1}$")  # GitHub issue #86, 87, 106
    if [[ ${#array[@]} -gt "0" ]]; then
        num="0"
        while [[ $num -lt "${#array[@]}" ]]; do
            check=$(printf %s "${array[num]}" | awk '{print $1}')
            if [[ ${check,,} == "size:" ]]; then
                ramsize=$(printf %s "${array[num]}" | awk '{print $2}')           # GitHub issue #86, 87
                bytes=$(printf %s "${array[num]}" | awk '{print $3}')             # GitHub issue #86, 87
                if [[ $ramsize =~ ^[0-9]+$ ]]; then  # Check $ramsize is numeric  # GitHub issue #86, 87
                    if [[ $bytes == "GB" ]]; then    # DSM 7.2 dmidecode returned GB
                        ramsize=$((ramsize * 1024))  # Convert to MB              # GitHub issue #107
                    fi
                    if [[ $ramtotal ]]; then
                        ramtotal=$((ramtotal +ramsize))
                    else
                        ramtotal="$ramsize"
                    fi
                fi
            fi
            num=$((num +1))
        done
    fi
    # Set mem_max_mb to the amount of installed memory
    setting="$(/usr/syno/bin/synogetkeyvalue $synoinfo mem_max_mb)"
    settingbak="$(/usr/syno/bin/synogetkeyvalue ${synoinfo}.bak mem_max_mb)"      # GitHub issue #107
    if [[ $ramtotal =~ ^[0-9]+$ ]]; then   # Check $ramtotal is numeric
        if [[ $ramtotal -gt "$setting" ]]; then
            /usr/syno/bin/synosetkeyvalue "$synoinfo" mem_max_mb "$ramtotal"
            # Check we changed mem_max_mb
            setting="$(/usr/syno/bin/synogetkeyvalue $synoinfo mem_max_mb)"
            if [[ $ramtotal == "$setting" ]]; then
                #echo -e "\nSet max memory to $ramtotal MB."
                ramgb=$((ramtotal / 1024))
                echo -e "\nSet max memory to $ramgb GB."
            else
                echo -e "\n${Error}ERROR${Off} Failed to change max memory!"
            fi

        elif [[ $setting -gt "$ramtotal" && $setting -gt "$settingbak" ]];  # GitHub issue #107
        then
            # Fix setting is greater than both ramtotal and default in syninfo.conf.bak
            /usr/syno/bin/synosetkeyvalue "$synoinfo" mem_max_mb "$settingbak"
            # Check we restored mem_max_mb
            setting="$(/usr/syno/bin/synogetkeyvalue $synoinfo mem_max_mb)"
            if [[ $settingbak == "$setting" ]]; then
                #echo -e "\nSet max memory to $ramtotal MB."
                ramgb=$((ramtotal / 1024))
                echo -e "\nRestored max memory to $ramgb GB."
            else
                echo -e "\n${Error}ERROR${Off} Failed to restore max memory!"
            fi

        elif [[ $ramtotal == "$setting" ]]; then
            #echo -e "\nMax memory already set to $ramtotal MB."
            ramgb=$((ramtotal / 1024))
            echo -e "\nMax memory already set to $ramgb GB."
        else [[ $ramtotal -lt "$setting" ]]
            #echo -e "\nMax memory is set to $setting MB."
            ramgb=$((setting / 1024))
            echo -e "\nMax memory is set to $ramgb GB."
        fi
    else
        echo -e "\n${Error}ERROR${Off} Total memory size is not numeric: '$ramtotal'"
    fi
fi


# Enable nvme support
# shellcheck disable=SC2010  # Don't warn about "Don't use ls | grep"
if ls /dev | grep -q nvme; then
    if [[ $m2 != "no" ]]; then
        # Check if nvme support is enabled
        setting="$(/usr/syno/bin/synogetkeyvalue $synoinfo supportnvme)"
        enabled=""
        if [[ ! $setting ]]; then
            # Add supportnvme="yes"
            /usr/syno/bin/synosetkeyvalue "$synoinfo" supportnvme "yes"
            enabled="yes"
        elif [[ $setting == "no" ]]; then
            # Change supportnvme="no" to "yes"
            /usr/syno/bin/synosetkeyvalue "$synoinfo" supportnvme "yes"
            enabled="yes"
        elif [[ $setting == "yes" ]]; then
            echo -e "\nNVMe support already enabled."
        fi

        # Check if we enabled nvme support
        setting="$(/usr/syno/bin/synogetkeyvalue $synoinfo supportnvme)"
        if [[ $enabled == "yes" ]]; then
            if [[ $setting == "yes" ]]; then
                echo -e "\nEnabled NVMe support."
            else
                echo -e "\n${Error}ERROR${Off} Failed to enable NVMe support!"
            fi
        fi
    fi
fi


# Enable m2 volume support
# shellcheck disable=SC2010  # Don't warn about "Don't use ls | grep"
if ls /dev | grep -q "nv[cm]"; then
    if [[ $m2 != "no" ]]; then
        if [[ $m2exists == "yes" ]]; then
            # Check if m2 volume support is enabled
            smp=support_m2_pool
            setting="$(/usr/syno/bin/synogetkeyvalue $synoinfo ${smp})"
            enabled=""
            if [[ ! $setting ]]; then
                # Add support_m2_pool="yes"
                #echo 'support_m2_pool="yes"' >> "$synoinfo"
                /usr/syno/bin/synosetkeyvalue "$synoinfo" "$smp" "yes"
                enabled="yes"
            elif [[ $setting == "no" ]]; then
                # Change support_m2_pool="no" to "yes"
                /usr/syno/bin/synosetkeyvalue "$synoinfo" "$smp" "yes"
                enabled="yes"
            elif [[ $setting == "yes" ]]; then
                echo -e "\nM.2 volume support already enabled."
            fi

            # Check if we enabled m2 volume support
            setting="$(/usr/syno/bin/synogetkeyvalue $synoinfo ${smp})"
            if [[ $enabled == "yes" ]]; then
                if [[ $setting == "yes" ]]; then
                    echo -e "\nEnabled M.2 volume support."
                else
                    echo -e "\n${Error}ERROR${Off} Failed to enable m2 volume support!"
                fi
            fi
        fi
    fi
fi


# Prevent drive db updates
if [[ $dsmversion -lt "73" ]]; then
    # Edit synoinfo.conf to prevent drive db updates
    dtu=drive_db_test_url
    url="$(/usr/syno/bin/synogetkeyvalue $synoinfo ${dtu})"
    disabled=""
    if [[ $nodbupdate == "yes" ]]; then
        if [[ ! $url ]]; then
            # Add drive_db_test_url="127.0.0.1"
            #echo 'drive_db_test_url="127.0.0.1"' >> "$synoinfo"
            /usr/syno/bin/synosetkeyvalue "$synoinfo" "$dtu" "127.0.0.1"
            # Junior boot
            #[ -d /tmpRoot ] && /tmpRoot/usr/syno/bin/synosetkeyvalue /tmpRoot/etc.defaults/synoinfo.conf "$dtu" "127.0.0.1"
            if [ -f /tmpRoot/usr/syno/bin/synosetkeyvalue ] && [ -f /tmpRoot/etc.defaults/synoinfo.conf ]; then
                /tmpRoot/usr/syno/bin/synosetkeyvalue /tmpRoot/etc.defaults/synoinfo.conf "$dtu" "127.0.0.1"
            fi
            disabled="yes"
        elif [[ $url != "127.0.0.1" ]]; then
            # Edit drive_db_test_url=
            /usr/syno/bin/synosetkeyvalue "$synoinfo" "$dtu" "127.0.0.1"
            # Junior boot
            #[ -d /tmpRoot ] && /tmpRoot/usr/syno/bin/synosetkeyvalue /tmpRoot/etc.defaults/synoinfo.conf "$dtu" "127.0.0.1"
            if [ -f /tmpRoot/usr/syno/bin/synosetkeyvalue ] && [ -f /tmpRoot/etc.defaults/synoinfo.conf ]; then
                /tmpRoot/usr/syno/bin/synosetkeyvalue /tmpRoot/etc.defaults/synoinfo.conf "$dtu" "127.0.0.1"
            fi
            disabled="yes"
        fi

        # Check if we disabled drive db auto updates
        url="$(/usr/syno/bin/synogetkeyvalue $synoinfo drive_db_test_url)"
        if [[ $disabled == "yes" ]]; then
            if [[ $url == "127.0.0.1" ]]; then
                echo -e "\nDisabled drive db auto updates."
            else
                echo -e "\n${Error}ERROR${Off} Failed to disable drive db auto updates!"
            fi
        else
            echo -e "\nDrive db auto updates already disabled."
        fi
    else
        # Re-enable drive db updates
        #if [[ $url == "127.0.0.1" ]]; then
        if [[ $url ]]; then
            # Delete "drive_db_test_url=127.0.0.1" line (inc. line break)
            sed -i "/drive_db_test_url=*/d" "$synoinfo"
            sed -i "/drive_db_test_url=*/d" /etc/synoinfo.conf

            # Check if we re-enabled drive db auto updates
            url="$(/usr/syno/bin/synogetkeyvalue $synoinfo drive_db_test_url)"
            if [[ $url != "127.0.0.1" ]]; then
                echo -e "\nRe-enabled drive db auto updates."
            else
                echo -e "\n${Error}ERROR${Off} Failed to enable drive db auto updates!"
            fi
        else
            echo -e "\nDrive db auto updates already enabled."
        fi
    fi
else
    # Is DSM 7.3 or later
    if [[ -f /var/packages/SynoOnlinePack_v3/INFO ]]; then
        SOPinfo="/var/packages/SynoOnlinePack_v3/INFO"
    elif [[ -f /var/packages/SynoOnlinePack_v2/INFO ]]; then
        SOPinfo="/var/packages/SynoOnlinePack_v2/INFO"
    else
        SOPinfo="/var/packages/SynoOnlinePack/INFO"
    fi
    SOPpkgver="$(/usr/syno/bin/synogetkeyvalue $SOPinfo version)"

    if [[ $nodbupdate == "yes" ]]; then
        if [[ ${SOPpkgver:0:4} != "9999" ]]; then
            # Prepend version with 9999
            /usr/syno/bin/synosetkeyvalue "$SOPinfo" version "9999$SOPpkgver"
            disabled="yes"
        fi

        # Check if we disabled drive db auto updates
        SOPpkgver2="$(/usr/syno/bin/synogetkeyvalue $SOPinfo version)"
        if [[ $disabled == "yes" ]]; then
            if [[ $SOPpkgver2 -gt "$SOPpkgver" ]]; then
                echo -e "\nDisabled drive db auto updates."
            else
                echo -e "\n${Error}ERROR${Off} Failed to disable drive db auto updates!"
            fi
        else
            echo -e "\nDrive db auto updates already disabled."
        fi
    else
        # Re-enable drive db updates
        if [[ ${SOPpkgver:0:4} == "9999" ]]; then
            # Remove 9999 from version
            /usr/syno/bin/synosetkeyvalue "$SOPinfo" version "${SOPpkgver:4}"

            # Check if we re-enabled drive db auto updates
            SOPpkgver2="$(/usr/syno/bin/synogetkeyvalue $SOPinfo version)"
            if [[ ${SOPpkgver2:0:4} != "9999" ]]; then
                echo -e "\nRe-enabled drive db auto updates."
            else
                echo -e "\n${Error}ERROR${Off} Failed to enable drive db auto updates!"
            fi
        else
            echo -e "\nDrive db auto updates already enabled."
        fi
    fi
fi


# Optionally disable "support_wdda"
setting="$(/usr/syno/bin/synogetkeyvalue $synoinfo support_wdda)"
if [[ $wdda == "no" ]]; then
    if [[ $setting == "yes" ]]; then
        # Disable support_wdda
        /usr/syno/bin/synosetkeyvalue "$synoinfo" support_wdda "no"
        setting="$(/usr/syno/bin/synogetkeyvalue "$synoinfo" support_wdda)"
        if [[ $setting == "no" ]]; then
            echo -e "\nDisabled support WDDA."
        fi
    elif [[ $setting == "no" ]]; then
        echo -e "\nSupport WDDA already disabled."
    fi
fi


# Enable creating pool on drives in M.2 adaptor card
if [[ -f "$strgmgr" && $buildnumber -gt 42962 ]]; then
    # DSM 7.1.1 and later
    if [[ ${#m2cards[@]} -gt "0" || $forcepci == "yes" ]]; then

        if grep -q 'notSupportM2Pool_addOnCard' "$strgmgr"; then
            # Backup storage_panel.js"

            if [[ $buildnumber -gt 64570 ]]; then
                # DSM 7.2.1 and later
                strgmgrver="$(/usr/syno/bin/synopkg version StorageManager)"
            elif [[ $buildnumber -ge 42962 ]]; then
                # DSM 7.1.1 to 7.2
                strgmgrver="${buildnumber}${smallfixnumber}"
            fi

            echo ""
            if [[ ! -f "${strgmgr}.$strgmgrver" ]]; then
                if cp -p "$strgmgr" "${strgmgr}.$strgmgrver"; then
                    echo -e "Backed up $(basename -- "$strgmgr")"
                else
                    echo -e "${Error}ERROR${Off} Failed to backup $(basename -- "$strgmgr")!"
                fi
            fi

            sed -i 's/notSupportM2Pool_addOnCard:this.T("disk_info","disk_reason_m2_add_on_card"),//g' "$strgmgr"
            sed -i 's/},{isConditionInvalid:0<this.pciSlot,invalidReason:"notSupportM2Pool_addOnCard"//g' "$strgmgr"
            # Check if we edited file
            if ! grep -q 'notSupportM2Pool_addOnCard' "$strgmgr"; then
                echo -e "Enabled creating pool on drives in M.2 adaptor card."
            else
                echo -e "${Error}ERROR${Off} Failed to enable creating pool on drives in M.2 adaptor card!"
            fi
        else
            echo -e "\nCreating pool in UI on drives in M.2 adaptor card already enabled."
        fi
    fi
fi


# Optionally update IronWolf Health Management
if [[ $arch == "x86_64" ]]; then
    if [[ $ihm == "yes" ]]; then
        setting="$(/usr/syno/bin/synogetkeyvalue $synoinfo support_ihm)"
        if [[ $setting != "yes" ]]; then
            # Enable support_ihm
            /usr/syno/bin/synosetkeyvalue "$synoinfo" support_ihm "yes"
            setting="$(/usr/syno/bin/synogetkeyvalue "$synoinfo" support_ihm)"
            if [[ $setting == "yes" ]]; then
                echo -e "\nEnabled support IronWolf Health Management."
            fi
        else
            echo -e "\nSupport IronWolf Health Management already enabled."
        fi

        if [[ ! -f /usr/syno/sbin/dhm_tool ]]; then
            # Install dhm_tool on models without it ('22 series and newer)
            # Untested
            md5hash="cf67c1d5006913297f85ca7f9d1795ba"
            branch="main"
            file_url="https://raw.githubusercontent.com/${repo}/${branch}/bin/dhm_tool"
            # install_binfile <file> <file-url> <destination> <chmod> <bundled-path> <hash>
            if ! install_binfile dhm_tool "$file_url" /usr/syno/sbin/dhm_tool "755" bin/dhm_tool "$md5hash"; then
                echo -e "${Error}ERROR${Off} Could not install dhm_tool - IronWolf Health Management is enabled but inactive."
            fi
        else
            # Check if dhm_tool needs updating
            dhm_version="$(/usr/syno/sbin/dhm_tool --version | grep "Utility Version" | awk '{print $NF}')"
            if ! printf "%s\n%s\n" "2.5.1" "$dhm_version" |
                sort --check=quiet --version-sort >/dev/null ; then

                # Backup existing dhm_tool
                backupdb "/usr/syno/sbin/dhm_tool"

                # Update dhm_tool
                md5hash="cf67c1d5006913297f85ca7f9d1795ba"
                branch="main"
                file_url="https://raw.githubusercontent.com/${repo}/${branch}/bin/dhm_tool"
                # install_binfile <file> <file-url> <destination> <chmod> <bundled-path> <hash>
                install_binfile dhm_tool "$file_url" /usr/syno/sbin/dhm_tool "755" bin/dhm_tool "$md5hash"

                # Check dhm_tool updated. The existing binary is still in place if the
                # install failed, so this reports the old version rather than erroring.
                dhm_version="$(/usr/syno/sbin/dhm_tool --version 2>/dev/null | grep "Utility Version" | awk '{print $NF}')"
                if [[ $dhm_version == "2.5.1" ]]; then
                    echo "Updated IronWolf Health Management."
                else
                    echo "${Error}ERROR${Off} Failed to update IronWolf Health Management!"
                fi
            else
                echo "IronWolf Health Management already updated."
            fi
        fi
    fi
fi


#------------------------------------------------------------------------------
# Verify

# Re-read the db files and synoinfo.conf to confirm the edits actually landed.
# Most failure paths above only print an ERROR and carry on, and the script ends
# in a bare "exit", so a run that patched nothing still reports success to
# systemd. This checks the end state instead of trusting that the steps ran.
# Every drive the script tried to add must now be in at least one host db file
verify_drive_in_db(){
    # $1 "model,fwrev,size_gb"
    local model fwrev f
    model=$(printf "%s" "$1" | cut -d"," -f 1)
    fwrev=$(printf "%s" "$1" | cut -d"," -f 2)
    [[ -z $model ]] && return 0
    for f in "${db1list[@]}" "${db2list[@]}"; do
        [[ -f "$f" ]] || continue
        getdbtype "$f"
        if [[ $dbtype -gt "6" ]]; then
            jq -e --arg m "$model" --arg fw "$fwrev" \
                '.disk_compatbility_info[$m] | has($fw)' "$f" >/dev/null 2>&1 && return 0
        else
            grep -q "$model" "$f" 2>/dev/null && return 0
        fi
    done
    return 1
}

verify_patched(){
    # $1 "quiet" to suppress per-item errors on a non-final attempt
    local quiet="$1" f num actual_sdc expected_sdc entry model fwrev
    verify_failed=""

    # An empty drive or db list means nothing was examined - that must not pass
    # as "verified", or a run that enumerated nothing looks like a success.
    if [[ ${#hdds[@]} -eq 0 ]] && [[ ${#nvmes[@]} -eq 0 ]]; then
        [[ $quiet != "quiet" ]] &&\
            echo -e "${Error}ERROR${Off} No drives were enumerated - nothing to verify."
        verify_failed=yes
        return
    fi
    if [[ ${#db1list[@]} -eq 0 ]] && [[ ${#db2list[@]} -eq 0 ]]; then
        [[ $quiet != "quiet" ]] &&\
            echo -e "${Error}ERROR${Off} No db files found - nothing to verify."
        verify_failed=yes
        return
    fi

    for num in "${!hdds[@]}"; do
        if ! verify_drive_in_db "${hdds[$num]}"; then
            [[ $quiet != "quiet" ]] &&\
                echo -e "${Error}ERROR${Off} $(printf "%s" "${hdds[$num]}" | cut -d"," -f 1) is ${Red}not${Off} in any db file!"
            verify_failed=yes
        fi
    done
    for num in "${!nvmes[@]}"; do
        if ! verify_drive_in_db "${nvmes[$num]}"; then
            [[ $quiet != "quiet" ]] &&\
                echo -e "${Error}ERROR${Off} $(printf "%s" "${nvmes[$num]}" | cut -d"," -f 1) is ${Red}not${Off} in any db file!"
            verify_failed=yes
        fi
    done

    # No drive this run found may be left marked incompatible in the db files.
    # Only those drives, and only the entries the edits write for them - their
    # firmware and the default: the host db is Synology's whole catalogue, and
    # drives that are not in this NAS keep whatever status Synology gave them.
    for entry in "${hdds[@]}" "${nvmes[@]}"; do
        model=$(printf "%s" "$entry" | cut -d"," -f 1)
        fwrev=$(printf "%s" "$entry" | cut -d"," -f 2)
        [[ -z $model ]] && continue
        for f in "${db1list[@]}" "${db2list[@]}"; do
            [[ -f "$f" ]] || continue
            getdbtype "$f"
            if [[ $dbtype -gt "6" ]]; then
                jq -e --arg m "$model" --arg fw "$fwrev" \
                    '.disk_compatbility_info[$m] // {} | [.[$fw], .default] | tostring | test("not_support|unverified")' \
                    "$f" >/dev/null 2>&1 || continue
            else
                grep "$model" "$f" 2>/dev/null | grep -q 'not_support\|unverified' || continue
            fi
            [[ $quiet != "quiet" ]] &&\
                echo -e "${Error}ERROR${Off} $model is still marked ${Red}incompatible${Off} in $(basename -- "$f")!"
            verify_failed=yes
        done
    done

    # synoinfo.conf must hold the disk compatibility value this run intended
    if [[ $force == "yes" ]]; then expected_sdc="no"; else expected_sdc="yes"; fi
    for f in "$synoinfo" /etc/synoinfo.conf; do
        [[ -f "$f" ]] || continue
        actual_sdc="$(/usr/syno/bin/synogetkeyvalue "$f" support_disk_compatibility)"
        if [[ -n $actual_sdc ]] && [[ $actual_sdc != "$expected_sdc" ]]; then
            [[ $quiet != "quiet" ]] &&\
                echo -e "${Error}ERROR${Off} $f has support_disk_compatibility=${Red}${actual_sdc}${Off}, expected ${expected_sdc}!"
            verify_failed=yes
        fi
    done
}

# Verify, and re-run the db edits once if anything did not land. Only the drive
# db patching is repeated - binary installs and card edits above are left alone.
verify_patched quiet
if [[ -n $verify_failed ]]; then
    echo -e "\nVerification failed - retrying the drive database edits."
    patch_drive_dbs
    verify_patched
    if [[ -z $verify_failed ]]; then
        echo -e "\nVerified: drives are patched (after retry)."
    fi
else
    echo -e "\nVerified: drives are patched."
fi

if [[ -n $verify_failed ]]; then
    echo -e "\n${Error}ERROR${Off} Verification ${Red}failed${Off} - drives are not fully patched."
fi


#------------------------------------------------------------------------------
# Finished

# Make Synology check disk compatibility
if [[ -f /usr/syno/sbin/synostgdisk ]]; then
    # On a first boot this runs before the space service has created
    # /run/space, and synostgdisk then fails to copy pool_compatibility into
    # it. Give it up to 30s to appear, then retry a failed check a few times.
    for _ in $(seq 1 15); do
        [[ -d /run/space ]] && break
        sleep 2
    done
    for try in 1 2 3; do
        /usr/syno/sbin/synostgdisk --check-all-disks-compatibility
        status=$?
        [[ $status -eq "0" ]] && break
        [[ $try -lt 3 ]] && sleep 5
    done
    if [[ $status -eq "0" ]]; then
        echo -e "\nDSM successfully checked disk compatibility."
        rebootmsg=yes  # Show reboot message at end
    else
        echo -e "\nDSM ${Red}failed${Off} to check disk compatibility with exit code $status"
        rebootmsg=yes  # Show reboot message at end
    fi
fi

# Show reboot message if required
if [[ $rebootmsg == "yes" ]]; then
    echo -e "\nYou may need to ${Cyan}reboot the Synology${Off} to see the changes."
fi

# Report the verification result, so a run that patched nothing does not look
# like a success. A bare "exit" returns the status of whatever ran last.
[[ -n $verify_failed ]] && exit 10

exit 0
