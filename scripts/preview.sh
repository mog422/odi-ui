#!/usr/bin/env bash
#
# Run the real daemon under qemu, on a host port, with fixture data behind it.
#
# The only other way to look at this page is to flash a stick and open a
# browser, which is a slow loop for a CSS bug. This serves the ACTUAL binary --
# same routing, same asset table, same auth -- with stubs for /etc/scripts/flash
# and /bin/diag that answer in the shapes the device does.
#
# The diag stub answers each command separately, which matters: an earlier
# version replied to every `pon get transceiver *` with one block, and the page
# then showed the temperature as the Rx power. That was the fixture being wrong,
# not the page, and it took a screenshot to notice.
#
#   scripts/preview.sh                     -> http://127.0.0.1:18080
#   PREVIEW_TRIAL=1 scripts/preview.sh     -> the same, mid trial boot
#   PREVIEW_DEV=1 scripts/preview.sh       -> with confirm-arp (192.168.1.2) and breadcrumbs.on set
#   PREVIEW_EPON=1 scripts/preview.sh      -> an EPON boot of odi-oss: the EPON link on Status, with
#                                             the levels of the one EPON line measured, and what the
#                                             OLT set; PON_MODE 2 and EPON_MAC_ADDR in the store
#   PREVIEW_MIB=dir scripts/preview.sh     -> `omcicli mib get <class>` answers from dir/<class>.txt,
#                                             a class with no file as an empty table. Read-only capture
#                                             from a stick (omcid answers this safely):
#     for c in 262 268 266 281 130 47 45 11 329 134 84 171; do
#       ssh root@192.168.1.1 "omcicli mib get $c" > dir/$c.txt; done
#   scripts/shot.mjs                       -> screenshots + console errors
#   docker rm -f odi-ui-preview            -> stop it
set -e
IMAGE=$(scripts/toolchain-image.sh)
docker rm -f odi-ui-preview >/dev/null 2>&1 || true
# --cap-add SYSLOG so the Tools tab has a kernel log to show: klogctl is
# refused in a default container. It reads the host VM's buffer, which is not
# what a stick would say but is the right SHAPE -- priority prefixes and all.
MIB_MOUNT=()
if [ -n "${PREVIEW_MIB:-}" ]; then MIB_MOUNT=(-v "$(cd "$PREVIEW_MIB" && pwd)":/mib:ro); fi
docker run -d --name odi-ui-preview -p 18080:18080 --cap-add SYSLOG -e PREVIEW_TRIAL -e PREVIEW_DEV -e PREVIEW_EPON \
  "${MIB_MOUNT[@]}" -v "$PWD":/src -w /src "$IMAGE" bash -c '
    mkdir -p /etc/confd /etc/config /etc/scripts
    cp schema/*.tsv web/*.html web/*.css web/*.js /etc/confd/
    # No credential file on purpose: this is the state a freshly flashed or
    # factory-reset stick is in, and the fallback plus its banner is exactly
    # what wants looking at. Write one here to preview the other state.
    cat > /etc/scripts/flash <<"FLASH"
#!/bin/sh
case "$1" in
all) cat <<XML
<Dir Name="MIB_TABLE">
  <Value Name="VLAN_MANU_TAG_VID" Value="110"/>
  <Value Name="VLAN_CFG_TYPE" Value="1"/>
  <Value Name="VLAN_MANU_MODE" Value="1"/>
  <Value Name="DEVICE_TYPE" Value="0"/>
  <Value Name="LAN_IP_ADDR" Value="192.168.0.3"/>
  <Value Name="GPON_SN" Value="4F44490012345678"/>
  <Value Name="PON_VENDOR_ID" Value="ODI0"/>
  <Value Name="GPON_PLOAM_PASSWD" Value="31323334353637383930"/>
  <Value Name="OMCI_CUSTOM_BDP" Value="258"/>
  <Value Name="OMCI_CUSTOM_RDP" Value="4"/>
  <Value Name="OMCI_CUSTOM_MCAST" Value="0"/>
  <Value Name="OMCI_CUSTOM_ME" Value="65792"/>
</Dir>
<Dir Name="SW_PORT_TBL"> <!--index=1-->
  <Value Name="PVID" Value="1"/>
</Dir>
XML
;;
set) echo "$2=$3" ;;
default) echo "Reset CS to default configuration success."; echo "Please reboot system." ;;
esac
FLASH
    chmod +x /etc/scripts/flash
    cat > /bin/diag <<"DIAG"
#!/bin/sh
# /api/l2 asks with arguments, not on stdin (see src/status.c), and answers
# from the odi-oss listing, which carries a multicast group as well.
if [ "$1" = "l2-table" ]; then cat /src/scripts/fixtures/l2-table-odi-oss.txt; exit 0; fi
while read -r l; do
  printf "RTK.0> %s\n" "$l"
  case "$l" in
   *"transceiver rx-power"*)    printf "  Rx Power          : -18.42 dBm\n" ;;
   *"transceiver tx-power"*)    printf "  Tx Power          : 2.15 dBm\n" ;;
   *"transceiver temperature"*) printf "  Temperature       : 45.50 C\n" ;;
   *"transceiver voltage"*)     printf "  Voltage           : 3.28 V\n" ;;
   *"transceiver bias-current"*) printf "  Bias Current      : 14.05 mA\n" ;;
   *onu-state*)  printf "  Operation State(O5)\n" ;;
   *alarm-status*) printf "  LOS Alarm         : clear\n  LOF Alarm         : clear\n  LCDA Alarm        : clear\n  SF Alarm          : clear\n  SD Alarm          : clear\n  TF Alarm          : clear\n  DACT Alarm        : clear\n" ;;
   # Unindented, as diag prints them, and moving with the clock so the
   # rates between two polls are not zero.
   *"counter port all"*) t=$(date +%s); d=$((t * 152000 % 1000000000)); u=$((t * 31000 % 1000000000))
     printf "Port: 0\nifInOctets                         : %d\nifOutOctets                        : %d\ndot1dTpPortInDiscards              : 0\n" $u $d
     printf "Port: 2\nifInOctets                         : %d\nifOutOctets                        : %d\ndot1dTpPortInDiscards              : 0\n" $d $u ;;
   *l2-table*) cat /src/scripts/fixtures/l2-table.txt ;;
   *) printf "  ok\n" ;;
  esac
done
DIAG
    chmod +x /bin/diag
    # The omcicli stub. ME 84 and 171 come from scripts/fixtures/omci/, which
    # is real device output; the rest are hand-built and the ATTRIBUTE NAMES in
    # them are assumptions, not captures. So a screenshot of the Services tab
    # proves the layout and the frame parsing, and proves nothing about whether
    # this firmware really calls the ME 7 version attribute "Version". Only
    # scripts/capture-omci.sh against a real stick settles that.
    cat > /bin/omcicli <<"OMCICLI"
#!/bin/sh
# PREVIEW_MIB: a captured MIB, one file per class, answers every mib get.
if [ -d /mib ] && [ "$1 $2" = "mib get" ]; then
  if [ -f "/mib/$3.txt" ]; then cat "/mib/$3.txt"; else printf "0 rows\n"; fi
  exit 0
fi
frame() { printf "XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX\n%s\nXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX\n" "$1"; }
case "$1 $2 $3" in
"mib get 84")  cat /src/scripts/fixtures/omci/84-VlanTagFilterData.txt ;;
"mib get 171") cat /src/scripts/fixtures/omci/171-ExtVlanTagOperCfgData.txt ;;
"mib get 7")
  frame SWImage
  printf "=================================\nEntityId: 0x0000\nVersion: ODI-260910-6861b53\nIsCommitted: 1\nIsActive: 1\nIsValid: 1\n=================================\n"
  printf "=================================\nEntityId: 0x0001\nVersion: V1.0-220923\nIsCommitted: 0\nIsActive: 0\nIsValid: 1\n=================================\n" ;;
"mib get 131")
  frame OltG
  printf "=================================\nEntityId: 0x0000\nOltVendorId: 0x414c434c\nEquipmentId: 0x00\nVersion: 0x00\nTime: 0x00\n=================================\n" ;;
"mib get 262")
  # What odi-oss omcid answered on a live stick for an entity the ONU
  # creates itself, before that was fixed in omcid: nothing at all.
  printf "0 rows\n" ;;
"mib get 268")
  # The odi-oss omcid shape (src/omci/respond/show.c, cli_row), which the
  # Services card used to misread as no GEM ports at all.
  for e in 1 2 3; do
    printf "268 GemPortCtp %s\n    PortID                   %04x\n    TcAdapterPtr             8000\n    Direction                03\n" "$e" $((1025 + e))
  done
  printf "3 rows\n" ;;
"get tables ") printf "class id: 2 OntData\nclass id: 7 SWImage\nclass id: 84 VlanTagFilterData\nclass id: 171 ExtVlanTagOperCfgData\n" ;;
"dump conn ") printf "no connection\n" ;;
*) printf "" ;;
esac
exit 0
OMCICLI
    chmod +x /bin/omcicli
    # A ping stub. The container has no /bin/ping, and its networking is not
    # the one a stick has, so this answers in the shape busybox ping does.
    cat > /bin/ping <<"PING"
#!/bin/sh
while [ $# -gt 1 ]; do shift; done
echo "PING $1 ($1): 56 data bytes"
echo "64 bytes from $1: seq=0 ttl=64 time=0.412 ms"
echo "64 bytes from $1: seq=1 ttl=64 time=0.388 ms"
echo "64 bytes from $1: seq=2 ttl=64 time=0.401 ms"
echo
echo "--- $1 ping statistics ---"
echo "3 packets transmitted, 3 packets received, 0% packet loss"
echo "round-trip min/avg/max = 0.388/0.400/0.412 ms"
PING
    chmod +x /bin/ping
    # An nv stub, so the Firmware tab shows the partition state a stick has.
    # Without it sw_active is unknown and every guard keyed on it opens up --
    # which is how the Write button came to be offered for both partitions.
    cat > /bin/nv <<"NV"
#!/bin/sh
case "$1 $2" in
"getenv sw_active")  echo "sw_active=0" ;;
"getenv "|"getenv")  printf "sw_active=0\nsw_commit=0\nsw_tryactive=2\nsw_version0=ODI-260910-6861b53\nsw_version1=V1.0-220923\n" ;;
"fallback "|"fallback") printf "Fallback environment: 1\nsw_active=0\nsw_commit=0\nsw_tryactive=2\n\n" ;;
"setenv"*)           ;;
esac
exit 0
NV
    chmod +x /bin/nv
    # PREVIEW_TRIAL=1 previews a trial boot: running slot 0, committed slot 1.
    if [ -n "$PREVIEW_TRIAL" ]; then sed -i "s/sw_commit=0/sw_commit=1/g" /bin/nv; fi
    # PREVIEW_DEV=1 previews the two development files on the Firmware tab.
    if [ -n "$PREVIEW_DEV" ]; then echo 192.168.1.2 > /etc/config/confirm-arp; : > /etc/config/breadcrumbs.on; fi
    # The slot probe reads /proc/mtd and the first 64 bytes of each kernel
    # partition, and a container has neither. qemu-user looks a path up under
    # its -L prefix first, so these stand in for them: slot 0 carries an
    # odi-oss kernel header, slot 1 the stock one (name and build time taken
    # from the V1.0-220923 base uImage).
    Q=/qroot
    mkdir -p $Q/proc $Q/dev
    printf "dev:    size   erasesize  name\nmtd4: 00148000 00010000 \"k0\"\nmtd5: 00274000 00010000 \"r0\"\nmtd6: 00148000 00010000 \"k1\"\nmtd7: 00274000 00010000 \"r1\"\n" > $Q/proc/mtd
    uimage() { # name, build time as 8 hex digits
      { printf "\047\005\031\126\000\000\000\000"; printf "$(printf %s "$2" | sed "s/../\\\\x&/g")"
        head -c 20 /dev/zero; printf "%s" "$1"; head -c $((32 - ${#1})) /dev/zero; }
    }
    # What the stick diagram reads besides diag: the ONU-ID from the odi-oss
    # GPON driver, the host link and the host lane mode, and a stick-sized
    # /proc/meminfo. /proc/stat is the container own.
    mkdir -p $Q/proc/odi_gpon $Q/sys/module/odi_switch/parameters /var/run
    printf "MemTotal:          27508 kB\nMemFree:            9120 kB\nMemAvailable:      14792 kB\n" > $Q/proc/meminfo
    printf "state 5 (O5)\nin_state_s 11520\no7_hold keep 0 held 0\nonu_id 13\n" > $Q/proc/odi_gpon/status
    printf "ctr_samples 11\nctr_ds_superframe 305491896\nctr_fec_now ds 1\nctr ds_gem_idle 4843967295\n" > $Q/proc/odi_gpon/counters
    # The counters behind the shared PON section. The file stands still, so
    # the section shows "measuring".
    echo 1 > $Q/sys/module/odi_switch/parameters/host_link
    printf "setting=2500basex\nrunning=2500basex\nphase=steady\n" > /var/run/host-serdes
    # PREVIEW_EPON=1 previews an EPON boot (odi-oss docs/EPON.md). The kernel
    # says so in /proc/odi_epon/status, oamd wrote its status file, and the
    # GPON state stays at O1, as on a stick. The levels are the ones the
    # module showed on the one EPON line measured, with the laser power
    # raised by 19 steps. Both files hold the MAC address of the link, which
    # the page must never show from them.
    if [ -n "$PREVIEW_EPON" ]; then
      mkdir -p $Q/proc/odi_epon
      printf "mode epon\nswitch_init 1\nactive 1\nlaser 1\nlaser_held_off 0\nlaser_power_made 112\nlaser_power_steps 19\ndying_gasp 0\ndata_hold 0\n" > $Q/proc/odi_epon/status
      printf "signal 1\nsignal_detect 1\nrx_sync 1\nrx_state 0x110\nfec_us 0\nfec_ds 0\nllid 0 valid 1 llid 0x0001 mac 02:aa:bb:cc:dd:ee flows 1\n" >> $Q/proc/odi_epon/status
      printf "irq 12\nlos 0\ncdr_resets 0\nregister_requests 3\nregistrations 2\nregistrations_failed 0\nderegistered 1\nrefused 0\nregister_last_flags 0x03\npon_rx_not_taken 0\noam_rx 120\noam_tx 118\n" >> $Q/proc/odi_epon/status
      printf "state up\nmac 02:aa:bb:cc:dd:ee\nsignal 1\nlaser 1\nhost_link 1\nregistered 1\nllid 0x0001\noam_complete 1\nolt_oui 00:0d:b6\nctc_version none\nauth none\nloopback 0\n" > /var/run/oamd.status
      printf "register_tries 3\nderegistered 1\noam_unanswered 0\ntk_gets 41\ntk_sets 17\ntk_unanswered 0\nkt_unanswered 0\nolt_sets_noted 3\n" >> /var/run/oamd.status
      printf "olt_set TK 07/00b8 whole ONU downstream rate limit: kbit/s 1000000 burst 16384 traffic type 0x1f queues 0x00 shapers 1\nolt_set KT a7/0002 address learning limit: addresses 8\nolt_set KT a7/001c time: 2026-12-04 18:58:09\n" >> /var/run/oamd.status
      printf "state 1 (O1)\nin_state_s 11520\nonu_id -1\nlaser_power_steps 19\n" > $Q/proc/odi_gpon/status
      sed -i "s/-18.42 dBm/-26.40 dBm/; s/: 2.15 dBm/: 3.87 dBm/; s/Operation State(O5)/Initial State(O1)/" /bin/diag
      sed -i "s|^\\(  <Value Name=\"PON_VENDOR_ID\".*\\)|\\1\\n  <Value Name=\"PON_MODE\" Value=\"2\"/>\\n  <Value Name=\"EPON_MAC_ADDR\" Value=\"02aabbccddee\"/>|" /etc/scripts/flash
    fi
    uimage "Linux Kernel Image 6.18" 68d8a6f0 > $Q/dev/mtd4
    uimage "Linux Kernel Image" 632d9a47 > $Q/dev/mtd6
    exec qemu-mips-static -L $Q build/confd 18080'
sleep 2
curl -s -o /dev/null -w "daemon: HTTP %{http_code}\n" -u admin:admin http://127.0.0.1:18080/
