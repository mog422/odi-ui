#!/bin/sh
# An EPON boot as confd sees it. Run inside an isolated toolchain container,
# loopback only (make epon-test).
#
# odi-oss boots the stick as an EPON ONU with PON_MODE 2 and EPON_MAC_ADDR
# (its docs/EPON.md): the kernel says so in /proc/odi_epon/status, oamd writes
# /var/run/oamd.status, and omcid and igmpd do not start. Neither file can be
# made in a container, so this runs build/confd-pon-test, which reads both
# from /tmp. A GPON boot first: the kernel says "mode none". Then the same
# daemon sees "mode epon", as a confd started beside the PON steps does, and
# from there on it is an EPON boot (the kind is kept once seen).
set -eu
mkdir -p /etc/config /etc/confd /etc/scripts /etc/init.d
printf 'admin:synthetic-password\n' > /etc/config/confd.auth
cp web/*.html web/*.js web/*.css schema/*.tsv /etc/confd/
kernel=/tmp/confd-epon-status
oamd=/tmp/confd-oamd-status
ran=/tmp/services-ran
marker=/etc/config/login-pon-state.on
rm -f "$kernel" "$oamd" "$ran" "$marker" /tmp/confd-pon-status /tmp/services-fail

# flash, as far as a write needs it: `set` echoes the read-back.
cat > /etc/scripts/flash <<'FLASH'
#!/bin/sh
[ "$1" = set ] && echo "$2=$3"
exit 0
FLASH
# diag, as far as the status scrape needs it: it answers on stdin.
cat > /bin/diag <<'DIAG'
#!/bin/sh
while read -r l; do printf 'RTK.0> %s\n  ok\n' "$l"; done
DIAG
# The hand tool of the image for its daemons. It records how it was called.
cat > /etc/init.d/services <<'SERVICES'
#!/bin/sh
echo "$*" >> /tmp/services-ran
[ -f /tmp/services-fail ] && { echo "services: could not signal oamd" >&2; exit 1; }
echo "$2: start requested (flag cleared, current process killed so init restarts it)"
SERVICES
chmod +x /etc/scripts/flash /bin/diag /etc/init.d/services

qemu-mips-static build/confd-pon-test 18080 > /tmp/confd-epon-test.log 2>&1 &
pid=$!
trap 'kill "$pid" 2>/dev/null || :; rm -f "$marker" "$kernel" "$oamd"' EXIT
url=http://127.0.0.1:18080
auth=admin:synthetic-password
body=/tmp/confd-epon-body
n=0
while ! curl -fsS --max-time 1 "$url/login" >/dev/null 2>&1; do
	n=$((n+1)); [ "$n" -lt 50 ] || exit 1; sleep 0.1
done

fail=0
# has <what> <text>: the last answer holds <text>. hasnt: it does not.
has() { if grep -qF -- "$2" "$body"; then echo "  ok    $1"; else echo "  FAIL  $1"; echo "        no '$2' in: $(head -c 600 "$body")"; fail=1; fi; }
hasnt() { if grep -qF -- "$2" "$body"; then echo "  FAIL  $1"; echo "        '$2' in: $(head -c 600 "$body")"; fail=1; else echo "  ok    $1"; fi; }
get() { curl --max-time 10 -sS -u "$auth" -o "$body" "$url$1"; }
post() { curl --max-time 40 -sS -u "$auth" -o "$body" -X POST --data "$2" "$url$1"; }
public() { curl --max-time 5 -sS -o "$body" "$url/api/pon-state"; }

# The file of the kernel, with the lines confd takes and the ones it must not:
# the MAC address of the link is in the LLID line.
kernel_file() {
	cat > "$kernel" <<KERNEL
mode $1
switch_init 1
active 1
laser 1
laser_held_off 0
dying_gasp 0
data_hold 0
signal 1
signal_detect 1
rx_sync 1
rx_state 0x110
fec_us 0
fec_ds 0
llid 0 valid 1 llid 0x0001 mac 02:aa:bb:cc:dd:ee flows 1
llid 1 valid 0 llid 0x0000 mac 00:00:00:00:00:00 flows 0
mac_regs 0x03600c 0x00000000 0x036010 0x00000001
irq 12
los 0
cdr_resets 0
register_requests 3
registrations 1
registrations_failed 0
deregistered 0
refused 0
register_last_flags 0x03
pon_rx_not_taken 0
oam_rx 120
oam_tx 118
events 9
KERNEL
}
# What oamd -s prints: its own MAC line, and what the OLT set.
oamd_file() {
	cat > "$oamd" <<OAMD
state $1
mac 02:aa:bb:cc:dd:ee
signal 1
laser 1
host_link 1
registered 1
llid 0x0001
oam_complete 1
olt_oui 00:0d:b6
ctc_version none
auth none
loopback 0
register_tries 3
oam_unanswered 0
tk_gets 41
tk_unanswered 0
tk_last_unanswered 07 00 b8 "quoted"
kt_unanswered 0
olt_sets_noted 2
olt_set TK 07/00b8 whole ONU downstream rate limit: kbit/s 1000000 burst 16384
olt_set KT a7/0002 address learning limit: addresses "8"
unknown_organisation 0
driver_errors 0
OAMD
}

echo "== a GPON boot of an image that has EPON"
kernel_file none
get /api/firmware;  has "the firmware answer says it is a GPON boot" '"pon":"gpon"'
get /api/status;    hasnt "a GPON boot has no epon member in the status" '"epon"'
                    hasnt "nor one of oamd" '"oamd"'
post /api/config 'EPON_ACCEPT_REBOOT=1'
has "an oamd key is stored on a GPON boot" '"name":"EPON_ACCEPT_REBOOT","ok":true'
has "and needs nothing there: no oamd runs" '"needs":[],"stock":false,"interrupts":false,"dormant":true'
post /api/config 'LOID=abc'
has "the LOID is an omcid key on a GPON boot" '"needs":["omci"],"stock":false,"interrupts":true,"dormant":false'
post /api/config 'OLT_SW_DOWNLOAD=reject'
has "the download answer is read by omcid at each step there" '"needs":[],"stock":false,"interrupts":false,"dormant":false'
post /api/config 'EPON_MAC_ADDR=02aabbccddee'
has "the address of the link is an identity key" 'identity key: resend with _confirm=identity'
post /api/config 'EPON_MAC_ADDR=02aabbccddee&PON_MODE=2&_confirm=identity'
has "the two keys that make an EPON boot need a reboot" '"needs":["reboot"]'
post /api/apply 'what=oamd'
has "the oamd action is refused on a GPON boot" 'this is not an EPON boot'
if [ -e "$ran" ]; then echo "  FAIL  and nothing was run for it"; fail=1; else echo "  ok    and nothing was run for it"; fi
post /api/switch 'name=login-pon-state.on&on=1'
printf 'state 5 (O5)\n' > /tmp/confd-pon-status
public; has "the sign-in page reads the GPON state on a GPON boot" '{"state":"registered"}'

echo "== the EPON step ran: an EPON boot from here on"
kernel_file epon
oamd_file up
get /api/firmware;  has "the firmware answer says it is an EPON boot" '"pon":"epon"'
get /api/status
has "the status has the kernel's lines" '"epon":{"mode":"epon","switch_init":"1","active":"1","laser":"1","laser_held_off":"0","data_hold":"0"'
has "the counters of the registration" '"registrations":"1"'
has "LLID entry 0 as three numbers" '"llid_valid":"1","llid":"0x0001","llid_flows":"1"'
has "what the OLT set, as a list, quotes escaped" '"oamd":{"olt_set":["TK 07/00b8 whole ONU downstream rate limit: kbit/s 1000000 burst 16384","KT a7/0002 address learning limit: addresses \"8\""]'
has "the state of oamd" '"state":"up"'
has "the OUI the OLT announced" '"olt_oui":"00:0d:b6"'
hasnt "never the MAC address of the link" '02:aa:bb:cc:dd:ee'
hasnt "nor a line that is not on the list (the kernel's)" 'mac_regs'
hasnt "nor one of oamd's" 'tk_last_unanswered'
# The answer is still one well-formed object. The python of the toolchain
# image has no json module; this answer holds only strings, lists and
# objects, which read the same as a Python literal.
if python3 -c 'import ast,sys; d=ast.literal_eval(open(sys.argv[1]).read()); assert d["epon"]["mode"]=="epon" and d["epon"]["llid"]=="0x0001" and len(d["oamd"]["olt_set"])==2 and d["oamd"]["olt_set"][1].endswith("addresses \"8\"") and d["oamd"]["state"]=="up"' "$body"; then
	echo "  ok    and the whole answer is one well-formed object"
else
	echo "  FAIL  and the whole answer is one well-formed object"; fail=1
fi

public; has "the sign-in page reads the state of oamd on an EPON boot: up" '{"state":"registered"}'
for s in inactive no-signal registering refused discovery; do
	oamd_file "$s"
	public; has "  $s is not registered" '{"state":"not_registered"}'
done
oamd_file bogus;  public; has "  a state confd does not know is unknown" '{"state":"unknown"}'
oamd_file upward; public; has "  and so is one that only starts like up" '{"state":"unknown"}'
rm -f "$oamd";    public; has "  no status file (oamd not running) is unknown" '{"state":"unknown"}'
get /api/status
has "without it the status still has the kernel's side" '"epon":{"mode":"epon"'
hasnt "and no oamd member" '"oamd"'
oamd_file up

echo "== what a save costs on an EPON boot"
post /api/config 'EPON_ACCEPT_REBOOT=2'
has "an oamd key needs the oamd action" '"needs":["oamd"],"stock":false,"interrupts":false,"dormant":false'
post /api/config 'EPON_TK_NAME=4GEONU&EPON_OAM_OUI=00:0d:b6&EPON_SILENT_MODE=0'
has "so do the keys that say what the stick is, and a stock key oamd reads" '"needs":["oamd"]'
post /api/config 'EPON_TK_OUI=001325&EPON_TK_PRODUCT=80328032&EPON_TK_CHIP=0203d80400008032'
has "the other places of the TK information answer are stored" '"name":"EPON_TK_CHIP","ok":true,"value":"0203d80400008032"'
has "and need oamd too" '"needs":["oamd"],"stock":false,"interrupts":false,"dormant":false'
post /api/config 'EPON_ACCEPT_REBOOT=3'
has "a reset that only re-registers the link is a value" '"name":"EPON_ACCEPT_REBOOT","ok":true,"value":"3"'
post /api/config 'LOID=abc&LOID_OLD=abc'
has "the LOID is read by oamd there, and its pair says nothing" '"needs":["oamd"],"stock":false,"interrupts":false,"dormant":false'
post /api/config 'OLT_SW_DOWNLOAD=keep'
has "the download answer takes keep, and is read by oamd when it starts" '"name":"OLT_SW_DOWNLOAD","ok":true,"value":"keep"'
has "so it needs oamd there" '"needs":["oamd"]'
post /api/config 'GPON_SN=ODIX12345678&_confirm=identity'
has "a key only omcid reads needs nothing: omcid does not run" '"needs":[],"stock":false,"interrupts":false,"dormant":true'
post /api/config 'IGMP_SNOOPING=1&GPON_MCAST_DROP=1'
has "nor do the igmpd key and the GPON multicast filter" '"needs":[],"stock":false,"interrupts":false,"dormant":true'
post /api/config 'HOST_PAUSE=1&SYSLOG_SERVER=192.168.1.50'
has "what does not depend on the PON is applied as on a GPON boot" '"needs":["syslog","pause"],"stock":false,"interrupts":false,"dormant":false'
post /api/config 'EPON_DATA_HOLD=1&EPON_ACCEPT_REBOOT=0'
has "a boot key beside an oamd key needs both" '"needs":["oamd","reboot"]'

echo "== the oamd action"
post /api/apply 'what=oamd'
has "it answers ok" '"ok":true,"applied":true'
has "with what the script said" 'oamd: start requested'
if [ "$(cat "$ran" 2>/dev/null)" = 'start oamd' ]; then echo "  ok    and ran services start oamd, once"; else echo "  FAIL  and ran services start oamd, once: $(cat "$ran" 2>/dev/null)"; fail=1; fi
: > /tmp/services-fail
post /api/apply 'what=oamd'
has "a script that fails is not ok" '"ok":false,"applied":false'
has "and its words are passed on" 'could not signal oamd'
rm -f /tmp/services-fail
mv /etc/init.d/services /etc/init.d/services.away
post /api/apply 'what=oamd'
has "an image without the script says so" 'this image has no /etc/init.d/services'
mv /etc/init.d/services.away /etc/init.d/services
post /api/apply 'what=oamdx'
has "a what that is not one is refused" 'what must be network'

[ "$fail" = 0 ] || { echo "epon-test: FAILED"; exit 1; }
echo 'ok: an EPON boot: PON kind, status members without the MAC, sign-in state, what a save needs, the oamd action'
