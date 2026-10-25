#!/bin/sh
#
# broadcom-wl userspace glue.
#
# This is the single place that knows the three things the rest of the
# integration (the netifd handler, the init script, the hotplug hook) should
# not have to:
#
#   1. where the userspace NVRAM lives and how to write it;
#   2. how OpenWrt's /etc/config/wireless maps onto the wl<N>_* variables that
#      wlconf, nas and eapd read;
#   3. how to bring a radio up with the driver's private ioctls.
#
# There is no cfg80211/mac80211 here. The driver is Broadcom's `wl` blob, so
# `iw`, `iwconfig` and hostapd have nothing to drive: configuration goes
# through wlconf (an ioctl pass driven entirely by wl<N>_* NVRAM), and WPA goes
# through nas/eapd. See README.md and userspace/{wlconf,nas}/README.md.
#
# The wl<N>_* variables do NOT live in the board's CFE NVRAM partition. The
# kernel driver reads that partition itself (via bcm47xx_nvram_get_contents())
# for calibration only; the configuration half lives in the firmadyne-derived
# libnvram that wlconf/nas/eapd link against. Every write below lands in that
# store, not in flash.

NVRAM_DIR="${NVRAM_DIR:-/firmadyne/libnvram}"
NVRAM_OVERRIDE_DIR="${NVRAM_OVERRIDE_DIR:-/firmadyne/libnvram.override}"
BCW_RUNDIR="${BCW_RUNDIR:-/var/run/broadcom-wl}"
BCW_LOCK="${BCW_LOCK:-$BCW_RUNDIR/lock}"
BCW_LOCK_TIMEOUT="${BCW_LOCK_TIMEOUT:-30}"

bcw_lock() {
	[ "${_BCW_LOCKED:-0}" = 1 ] && return 0
	mkdir -p "$BCW_RUNDIR" || return 1
	_i=0
	_empty=0
	while ! mkdir "$BCW_LOCK" 2>/dev/null; do
		_pid="$(cat "$BCW_LOCK/pid" 2>/dev/null)"
		if [ -n "$_pid" ] && ! kill -0 "$_pid" 2>/dev/null; then
			rm -rf "$BCW_LOCK"
			continue
		fi
		if [ -z "$_pid" ]; then
			_empty=$((_empty + 1))
			[ "$_empty" -ge 3 ] && rm -rf "$BCW_LOCK"
		fi
		if [ "$_i" -ge "$BCW_LOCK_TIMEOUT" ]; then
			logger -t broadcom-wl "timed out waiting for lock (holder ${_pid:-unknown})"
			return 1
		fi
		sleep 1
		_i=$((_i + 1))
	done
	printf '%s\n' "$$" > "$BCW_LOCK/pid"
	_BCW_LOCKED=1
	return 0
}

bcw_unlock() {
	[ "${_BCW_LOCKED:-0}" = 1 ] || return 0
	rm -rf "$BCW_LOCK"
	_BCW_LOCKED=0
}

# Refresh the intelligent front-panel LEDs (see /usr/sbin/broadcom-wl-leds).
# Fire-and-forget so radio bring-up never waits on the LED pass, and silent if
# the helper is absent (e.g. a build without the LED files).
bcw_leds() {
	[ -x /usr/sbin/broadcom-wl-leds ] || return 0
	/usr/sbin/broadcom-wl-leds "${1:-apply}" >/dev/null 2>&1 &
	return 0
}

# ---------------------------------------------------------------------------
# NVRAM store
# ---------------------------------------------------------------------------
#
# libnvram's nvram_get() reads one file per key out of NVRAM_DIR, and its first
# call in any process mounts a fresh tmpfs there and then copies
# NVRAM_OVERRIDE_DIR/* on top (nvram_set_default_image()). So a value has to be
# written to both: NVRAM_DIR for a store that is already mounted (live
# reconfiguration, which is the common case), and NVRAM_OVERRIDE_DIR for the
# very first process that mounts it (early boot). Writing both is idempotent.

bcw_nvset() {
	_k="$1"; shift
	_v="$*"
	mkdir -p "$NVRAM_DIR" "$NVRAM_OVERRIDE_DIR"
	printf '%s' "$_v" > "$NVRAM_DIR/$_k"
	printf '%s' "$_v" > "$NVRAM_OVERRIDE_DIR/$_k"
}

bcw_nvget() {
	[ -f "$NVRAM_DIR/$1" ] && cat "$NVRAM_DIR/$1"
}

# ---------------------------------------------------------------------------
# Band -> netdev
# ---------------------------------------------------------------------------
#
# With intf_name=wl%d the driver names the two radios' primary netdevs wl0 and
# wl1 in PCI probe order, and that order is *not* the band order. On the
# WZR-1750DHP the 5GHz BCM4360 enumerates before the 2.4GHz BCM4331, so wl0 is
# the 5GHz radio and wl1 is 2.4GHz. LuCI addresses radios by band (option band
# '2g'/'5g'), so the name has to be resolved, not assumed.
#
# The live netdev is authoritative: the driver points
# /sys/class/net/wlN/device at the PCI function, and that function's `device`
# file is the chip id the driver matched. Detection needs the module loaded, so
# a small board default covers the window before insmod runs.

bcw_pciid_to_band() {
	case "$1" in
	0x4331|0x4332)               echo 2g ;;   # BCM4331 2.4GHz 11n
	0x4352|0x4360|0x43a0|0x43b1) echo 5g ;;   # BCM435x/4360/43a0 5GHz 11ac
	*)                           echo "" ;;
	esac
}

# Band carried by a live wlN netdev; empty if it is not a primary wl iface.
bcw_iface_band() {
	_d="/sys/class/net/$1/device"
	[ -e "$_d/device" ] || return 0
	bcw_pciid_to_band "$(cat "$_d/device" 2>/dev/null)"
}

# Resolve a UCI band to the wl<N> netdev that actually carries it.
bcw_band_to_ifname() {
	case "$1" in
	2g|11b|11g|b|g) _want=2g ;;
	5g|11a|a)       _want=5g ;;
	*)              echo ""; return 0 ;;
	esac
	# 1. A live radio whose chip id matches wins.
	for _if in $(bcw_all_wl_ifaces); do
		[ "$(bcw_iface_band "$_if")" = "$_want" ] && { echo "$_if"; return 0; }
	done
	# 2. Module not up yet: fall back to the WZR-1750DHP probe order.
	case "$_want" in
	2g) echo wl1 ;;
	5g) echo wl0 ;;
	esac
}

# wlconf takes the OS netdev name (wl0/wl1). The unit and the name are the
# same here because the module is loaded with intf_name=wl%d.
bcw_unit_to_ifname() {
	echo "wl$1"
}

# ---------------------------------------------------------------------------
# htmode -> Broadcom width settings
# ---------------------------------------------------------------------------
#
# wlconf builds the chanspec from wl<N>_channel plus wl<N>_nmode / _vhtmode /
# _bw_cap / _nctrlsb (wlconf.c, the WLCONF_PHYTYPE_11N branch around line 2327).
# bw_cap is the *cumulative* WLC_BW_CAP_* mask, not a single bit: wlconf
# compares it against WLC_BW_CAP_80MHZ (0x7) and only then picks the wide
# chanspec, so a bare 0x4 falls back to 20MHz. 20MHz=0x1, 40MHz=0x3, 80MHz=0x7
# (20|40|80).

bcw_apply_htmode() {
	_unit="$1"; _htmode="$2"; _band="$3"; _channel="$4"
	_nmode=1; _vht=0; _bwcap=1; _width=20; _ctrlsb=""

	case "$_htmode" in
	NOHT|"") _nmode=0; _bwcap=1;  _width=20 ;;
	HT20)    _nmode=1; _bwcap=1;  _width=20 ;;
	HT40|HT40+|HT40-) _nmode=1; _bwcap=3; _width=40 ;;
	VHT20)   _nmode=1; _vht=1; _bwcap=1;  _width=20 ;;
	VHT40|HT40B) _nmode=1; _vht=1; _bwcap=3; _width=40 ;;
	VHT80)   _nmode=1; _vht=1; _bwcap=7;  _width=80 ;;
	VHT160)  _nmode=1; _vht=1; _bwcap=15; _width=160 ;;
	esac

	# 40MHz needs a control sideband. HT40+/- spells it out; bare HT40/VHT40
	# derives it the way wlconf's own fallback does.
	if [ "$_width" = 40 ]; then
		case "$_htmode" in
		HT40+) _ctrlsb="upper" ;;
		HT40-) _ctrlsb="lower" ;;
		*)
			if [ "$_band" = 2g ]; then
				[ "$_channel" -lt 7 ] 2>/dev/null && _ctrlsb="lower" || _ctrlsb="upper"
			else
				# 5GHz: block start (36,44,..) -> lower, block end (40,48,..) -> upper.
				[ $(( _channel / 4 % 2 )) = 1 ] 2>/dev/null && _ctrlsb="lower" || _ctrlsb="upper"
			fi
			;;
		esac
	fi

	# 80MHz needs the 80MHz control-word (ll/lu/ul/uu). "ll" is the safe
	# default and what most APs use.
	if [ "$_width" = 80 ] && [ -z "$_ctrlsb" ]; then
		_ctrlsb="ll"
	fi

	bcw_nvset "wl${_unit}_nmode" "$_nmode"
	[ "$_vht" = 1 ] && bcw_nvset "wl${_unit}_vhtmode" 1 || bcw_nvset "wl${_unit}_vhtmode" 0
	bcw_nvset "wl${_unit}_bw_cap" "$_bwcap"
	bcw_nvset "wl${_unit}_nbw_cap" "$_bwcap"
	[ -n "$_ctrlsb" ] && bcw_nvset "wl${_unit}_nctrlsb" "$_ctrlsb"

	# wlconf's channel+bw_cap+nctrlsb path derives the 80MHz centre channel as
	# "configured + 6", i.e. it only works when the configured channel is the
	# *block start* (149 -> centre 155). Any other control channel in the block
	# (e.g. 157) then lands on a non-existent centre (163), the driver rejects
	# the chanspec, and the radio silently stays at its 20MHz default. So spell
	# the chanspec out for 80MHz and let wf_chspec_aton() pick the correct
	# centre and control sideband; wlconf takes an explicit wl<N>_chanspec
	# verbatim (wlconf.c ~2364). Clear it for every other width so a later
	# 40/20MHz apply is not pinned to a stale 80MHz chanspec.
	if [ "$_width" = 80 ]; then
		bcw_nvset "wl${_unit}_chanspec" "${_channel}/80"
	else
		rm -f "$NVRAM_DIR/wl${_unit}_chanspec" "$NVRAM_OVERRIDE_DIR/wl${_unit}_chanspec"
	fi
}

# First legal channel for the band, as reported by the driver. Used to turn UCI
# "auto" into a concrete channel: there is no usable ACS here -- wlconf's auto
# path (wlconf_auto_chanspec) applies a 20MHz chanspec and ignores the
# configured width -- whereas a concrete channel goes through the width-aware
# chanspec path. Falls back to the band's first channel if wl cannot be queried.
bcw_first_channel() {
	_i="$1"; _b="$2"; _c=""
	for _v in $(wl -i "$_i" channels 2>/dev/null); do _c="$_v"; break; done
	if [ -z "$_c" ]; then
		case "$_b" in
		2g|11b|11g|b|g) _c=1 ;;
		*)              _c=36 ;;
		esac
	fi
	echo "$_c"
}

# ---------------------------------------------------------------------------
# encryption -> akm / crypto / wep / auth
# ---------------------------------------------------------------------------
#
# nas reads this back through libshared's get_wsec() (wlif_utils.c):
#   wl<N>_akm     "psk" -> WPA, "psk2" -> WPA2, both -> mixed, "" -> open
#   wl<N>_crypto  "aes" / "tkip" / "tkip+aes"
#   wl<N>_wpa_psk the passphrase
#   wl<N>_auth_mode  "radius" selects enterprise, anything else is PSK
#   wl<N>_auth    1 makes eapd skip the interface (shared-key 802.11 auth)

bcw_apply_encryption() {
	local _unit _enc _key _akm _crypto _wep _auth _auth_mode _radius
	_unit="$1"; _enc="$2"; _key="$3"
	# Older handler versions clobbered the radio unit here and left a stale
	# per-VIF list (wl0.1_vifs) behind. Only wl<N>_vifs is valid for wlconf.
	case "$_unit" in
	*.*) rm -f "$NVRAM_DIR/wl${_unit}_vifs" "$NVRAM_OVERRIDE_DIR/wl${_unit}_vifs" ;;
	esac
	_akm=""; _crypto="aes"; _wep="disabled"; _auth=0; _auth_mode="none" _radius=0

	case "$_enc" in
	""|none)
		_akm=""; _wep="disabled" ;;
	wep-open)
		_akm=""; _wep="enabled"; _auth=0 ;;
	wep-shared)
		_akm=""; _wep="enabled"; _auth=1 ;;
	wep|wep-mixed)
		_akm=""; _wep="enabled"; _auth=0 ;;
	psk)
		_akm="psk"; _crypto="tkip" ;;
	psk+aes|psk2)
		_akm="psk2"; _crypto="aes" ;;
	psk+tkip)
		_akm="psk"; _crypto="tkip" ;;
	psk-mixed|psk2+ccmp)
		_akm="psk psk2"; _crypto="aes" ;;
	psk-mixed+tkip)
		_akm="psk psk2"; _crypto="tkip" ;;
	psk-mixed+tkip+aes|psk2+tkip+aes)
		_akm="psk psk2"; _crypto="tkip+aes" ;;
	wpa|wpa2|wpa-mixed|wpa3|sae|owe)
		# Supplicant/enterprise or WPA3. This driver's nas speaks the
		# original Broadcom WPA/WPA2 ioctl path only; refuse rather than
		# silently start an open network.
		logger -t broadcom-wl "encryption '$_enc' is not supported by nas; refusing"
		return 1 ;;
	*radius*)
		_akm="wpa2"; _crypto="aes"; _auth_mode="radius" _radius=1 ;;
	*)
		logger -t broadcom-wl "unknown encryption '$_enc'; treating as open"
		_akm="" ;;
	esac

	bcw_nvset "wl${_unit}_akm" "$_akm"
	bcw_nvset "wl${_unit}_crypto" "$_crypto"
	bcw_nvset "wl${_unit}_wep" "$_wep"
	bcw_nvset "wl${_unit}_auth" "$_auth"
	bcw_nvset "wl${_unit}_auth_mode" "$_auth_mode"
	[ -n "$_key" ] && bcw_nvset "wl${_unit}_wpa_psk" "$_key"
	return 0
}

# ---------------------------------------------------------------------------
# Per-radio apply
# ---------------------------------------------------------------------------
#
# The netifd handler writes a shell-sourceable spec (see files/lib/netifd/
# wireless/broadcom.sh) and calls `broadcom-wl-ctl apply <file>`. Variables:
#
#   RADIO, UNIT, BAND, CHANNEL, HTMODE, COUNTRY, TXPOWER
#   IFACE_<n>_SECTION / _IFNAME / _MODE / _SSID / _ENC / _KEY / _HIDDEN /
#   _ISOLATE / _MAXASSOC / _MACADDR
#
# The first AP iface becomes the primary BSS (wl<UNIT>); the rest become
# virtual BSS wl<UNIT>.<k>, listed in wl<UNIT>_vifs exactly the way wlconf
# expects (wlconf_get_bsscfgs()).

bcw_radio_apply() {
	_spec="$1"
	[ -r "$_spec" ] || return 1
	# shellcheck disable=SC1090
	. "$_spec"
	bcw_security_invalidate

	# UNIT is authoritative when the caller supplied it (the netifd handler
	# resolves band -> wl<N> and puts it in the spec). Fall back to resolving
	# here so a hand-written spec with only BAND still works.
	_unit="$UNIT"
	if [ -z "$_unit" ]; then
		_ifname="$(bcw_band_to_ifname "$BAND")"
		_unit="${_ifname#wl}"
	else
		_ifname="$(bcw_unit_to_ifname "$_unit")"
	fi

	# Remove stale per-VIF lists left by older handler versions. wlconf only
	# understands wl<N>_vifs; a leftover wl<N>.<k>_vifs is never read and makes
	# the radio look like it still owns a virtual BSS.
	rm -f "$NVRAM_DIR/wl${_unit}."*"_vifs" "$NVRAM_OVERRIDE_DIR/wl${_unit}."*"_vifs"

	# Static per-radio identity. phytype=v (11AC) is what both radios report;
	# nband is what wlconf uses to pick the band for an 11N/11AC phytype.
	bcw_nvset "wl${_unit}_phytype" "v"
	case "$BAND" in
	2g|11b|11g|b|g) bcw_nvset "wl${_unit}_nband" 2 ;;
	5g|11a|a)       bcw_nvset "wl${_unit}_nband" 5 ;;
	esac
	bcw_nvset "wl${_unit}_radio" 1
	bcw_nvset "wl${_unit}_bss_enabled" 1

	# Channel. UCI "auto" has no usable ACS here (wlconf's auto path applies a
	# 20MHz chanspec and ignores the configured width), so resolve it to the
	# first legal channel for the band. A concrete channel goes through the
	# width-aware chanspec path in wlconf instead.
	case "$CHANNEL" in
	""|auto) _channel="$(bcw_first_channel "$_ifname" "$BAND")" ;;
	*)       _channel="$CHANNEL" ;;
	esac
	bcw_nvset "wl${_unit}_channel" "$_channel"

	bcw_apply_htmode "$_unit" "$HTMODE" "$BAND" "$_channel"

	[ -n "$COUNTRY" ] && bcw_nvset "wl${_unit}_country_code" "$COUNTRY"
	[ -n "$TXPOWER" ] && bcw_nvset "wl${_unit}_tpc_db" "$TXPOWER"

	# Radio-wide housekeeping defaults. All are read by wlconf with
	# nvram_safe_get(), where a missing key reads as "" and atoi("")==0, so
	# these are safe to fix to sane values rather than leaving unset.
	bcw_nvset "wl${_unit}_frameburst" 1
	bcw_nvset "wl${_unit}_gmode" 1
	bcw_nvset "wl${_unit}_bcn" 100
	bcw_nvset "wl${_unit}_dtim" 2
	bcw_nvset "wl${_unit}_mrate" 0

	# Interfaces. Primary first, then virtual BSS.
	for _bf in "$NVRAM_DIR/wl${_unit}."*"_bss_enabled"; do
		[ -e "$_bf" ] || continue
		bcw_nvset "$(basename "$_bf")" 0
	done
	_vifs=""
	_pk=0
	_idx=0
	_has_ap=0
	_has_sta=0
	while :; do
		eval "_sec=\${IFACE_${_idx}_SECTION:-}"
		[ -n "$_sec" ] || break
		eval "_mode=\${IFACE_${_idx}_MODE:-ap}"
		[ "$_mode" = "ap" ] && _has_ap=1
		[ "$_mode" = "sta" ] && _has_sta=1
		eval "_ssid=\${IFACE_${_idx}_SSID:-}"
		eval "_enc=\${IFACE_${_idx}_ENC:-none}"
		eval "_key=\${IFACE_${_idx}_KEY:-}"
		eval "_hidden=\${IFACE_${_idx}_HIDDEN:-0}"
		eval "_isolate=\${IFACE_${_idx}_ISOLATE:-0}"
		eval "_maxassoc=\${IFACE_${_idx}_MAXASSOC:-0}"
		eval "_macaddr=\${IFACE_${_idx}_MACADDR:-}"

		if [ "$_mode" != ap ] && [ "$_mode" != sta ]; then
			logger -t broadcom-wl "mode '$_mode' not supported on $_ifname; skipping $_sec"
			_idx=$((_idx + 1))
			continue
		fi

		if [ "$_pk" = 0 ]; then
			_prefix="wl${_unit}_"
			_ifsec="$_ifname"
		else
			_vif="wl${_unit}.${_pk}"
			_prefix="wl${_unit}.${_pk}_"
			_ifsec="$_vif"
			_vifs="$_vifs $_vif"
		fi

		eval "_bssid=\${IFACE_${_idx}_BSSID:-}"

		bcw_nvset "${_prefix}ifname" "$_ifsec"
		bcw_nvset "${_prefix}ssid" "$_ssid"
		if [ "$_mode" = "sta" ]; then
			bcw_nvset "${_prefix}mode" "sta"
			[ -n "$_bssid" ] && bcw_nvset "${_prefix}bssid" "$_bssid"
		else
			bcw_nvset "${_prefix}mode" "ap"
			bcw_nvset "${_prefix}closed" "$_hidden"
			bcw_nvset "${_prefix}ap_isolate" "$_isolate"
			[ "$_maxassoc" != 0 ] && bcw_nvset "${_prefix}maxassoc" "$_maxassoc"
		fi
		bcw_nvset "${_prefix}bss_enabled" 1
		[ -n "$_macaddr" ] && bcw_nvset "${_prefix}hwaddr" "$_macaddr"

		if [ "$_mode" = "sta" ]; then
			bcw_apply_encryption "$_unit" "$_enc" "$_key" || return 1
		else
			if [ "$_pk" = 0 ]; then
				bcw_apply_encryption "$_unit" "$_enc" "$_key" || return 1
			else
				bcw_apply_encryption "$_unit.$_pk" "$_enc" "$_key" || return 1
			fi
		fi

		_pk=$((_pk + 1))
		_idx=$((_idx + 1))
	done

	# Enable apsta if both AP and STA are present on the same radio
	if [ "$_has_sta" = 1 ] && [ "$_has_ap" = 1 ]; then
		bcw_nvset "wl${_unit}_apsta" 1
	else
		bcw_nvset "wl${_unit}_apsta" 0
	fi

	# Hand the list of virtual BSS to wlconf. Empty means "primary only".
	bcw_nvset "wl${_unit}_vifs" "$(echo $_vifs)"
}

# ---------------------------------------------------------------------------
# up / down
# ---------------------------------------------------------------------------
#
# `up` does the whole configuration pass and ends in WLC_UP, but it disables
# every BSS on the way in. The BSS-enable loop lives only in `start`, so both
# are required, and in this order (see userspace/wlconf/README.md).

bcw_radio_up() {
	_unit="$1"
	_ifname="$(bcw_unit_to_ifname "$_unit")"
	bcw_security_invalidate
	wlconf "$_ifname" up
	wlconf "$_ifname" start
	# WLC_UP brings the radio up but leaves the netdev administratively down.
	# netifd's wireless glue only marks the netdev as a bridge master when the
	# handler reports it via set_vif(); it does not set IFF_UP itself, so the
	# port never joins br-lan and no traffic flows. Bring it up here.
	ip link set "$_ifname" up
	for _vif in $(bcw_nvget "wl${_unit}_vifs"); do
		ip link set "$_vif" up 2>/dev/null
	done
	for _vif in /sys/class/net/wl${_unit}.*; do
		[ -e "$_vif" ] || continue
		_vif="$(basename "$_vif")"
		case " $(bcw_nvget "wl${_unit}_vifs") " in
		*" $_vif "*) : ;;
		*)
			ip link set "$_vif" nomaster 2>/dev/null
			ip link set "$_vif" down 2>/dev/null
			;;
		esac
	done
	bcw_sync_wl_hwaddrs
	bcw_sync_bridge_hwaddrs
	bcw_leds apply
}

bcw_radio_down() {
	_unit="$1"
	_ifname="$(bcw_unit_to_ifname "$_unit")"
	bcw_security_invalidate
	wlconf "$_ifname" down
}

# ---------------------------------------------------------------------------
# WPA (nas + eapd)
# ---------------------------------------------------------------------------
#
# eapd owns the PF_PACKET socket on ETHER_TYPE_BRCM and needs a *bridge* to
# bind it to: it resolves each wl netdev to its bridge through
# get_ifname_by_wlmac(), which reads lan_ifname/lan_ifnames. So the values
# below matter and are not decorative -- without them eapd binds nothing and
# nas blocks forever in select() having never seen an association.
#
# eapd takes the list of radios once (`eapd -nas wl0 wl1`), so this is a
# radio-agnostic operation: it is re-run whenever a radio is set up and starts
# (or leaves alone) the pair as a whole.

bcw_all_wl_ifaces() {
	# Primary netdevs only: wl0, wl1, ... (not the wl0.1 virtual BSS).
	for _n in /sys/class/net/wl[0-9]*; do
		[ -e "$_n" ] || continue
		_n="$(basename "$_n")"
		case "$_n" in *.*) continue ;; esac
		echo "$_n"
	done
}

bcw_all_wl_netdevs() {
	# Primary and virtual (wl0.1) netdevs, in driver/sysfs order.
	for _n in /sys/class/net/wl[0-9]*; do
		[ -e "$_n" ] || continue
		basename "$_n"
	done
}

bcw_wl_netdev_state() {
	for _if in $(bcw_all_wl_netdevs); do
		_idx="$(cat "/sys/class/net/$_if/ifindex" 2>/dev/null)"
		_mac="$(wl -i "$_if" cur_etheraddr 2>/dev/null | tr 'A-F' 'a-f')"
		[ -n "$_mac" ] || _mac="$(cat "/sys/class/net/$_if/address" 2>/dev/null)"
		printf '%s %s %s\n' "$_if" "$_idx" "$_mac"
	done
}

bcw_security_invalidate() {
	rm -f "$BCW_RUNDIR/daemons.state" "$BCW_RUNDIR/daemons.netdevs"
}

bcw_sync_wl_hwaddrs() {
	for _if in $(echo $(bcw_all_wl_netdevs) $(bcw_ap_bridge_map | awk 'NF {print $2}')); do
		_v="$(bcw_nvget "${_if}_hwaddr")"
		[ -n "$_v" ] || _v="$(cat "$NVRAM_OVERRIDE_DIR/${_if}_hwaddr" 2>/dev/null)"
		[ -n "$_v" ] || continue
		bcw_nvset "${_if}_hwaddr" "$_v"
	done
}

# eapd's PF_PACKET socket is bound to the bridge, and the bridge only passes
# unicast EAPOL addressed to its own MAC. netifd creates a bridge with the
# first port's netdev MAC, but a virtual BSS's BSSID (wl -i wl0.1
# cur_etheraddr) is not that netdev MAC. If br-vpn is left at ...:b5 while
# wl0.1 beacons as ...:b6, every EAPOL to ...:b6 is dropped by the bridge and
# the client never gets msg1. Align single-WPA bridges to their BSSID; a bridge
# carrying several WPA BSSIDs cannot match all of them, so make that bridge
# promiscuous instead.
bcw_sync_bridge_hwaddrs() {
	_bs_map="$(bcw_ap_bridge_map)"
	for _bs_br in $(printf '%s\n' "$_bs_map" | awk 'NF {print $1}' | awk '!seen[$0]++'); do
		[ -d "/sys/class/net/$_bs_br" ] || continue
		_bs_wpa=0
		_bs_bssid=""
		for _bs_dev in $(printf '%s\n' "$_bs_map" | awk -v b="$_bs_br" '$1==b {print $2}'); do
			[ -d "/sys/class/net/$_bs_dev" ] || continue
			[ -n "$(bcw_nvget "${_bs_dev}_akm")" ] || continue
			_bs_wpa=$((_bs_wpa + 1))
			_bs_bssid="$(wl -i "$_bs_dev" cur_etheraddr 2>/dev/null | \
				awk '{print $NF}' | tr 'A-F' 'a-f')"
		done
		[ "$_bs_wpa" -gt 0 ] || continue
		if [ "$_bs_wpa" -eq 1 ] && [ -n "$_bs_bssid" ]; then
			_bs_cur="$(cat "/sys/class/net/$_bs_br/address" 2>/dev/null | tr 'A-F' 'a-f')"
			[ "$_bs_cur" = "$_bs_bssid" ] && continue
			if ip link set dev "$_bs_br" address "$_bs_bssid" 2>/dev/null; then
				logger -t broadcom-wl "aligned $_bs_br MAC to $_bs_bssid for EAPOL"
			else
				logger -t broadcom-wl "failed to align $_bs_br MAC to $_bs_bssid"
			fi
		else
			ip link set dev "$_bs_br" promisc on 2>/dev/null
		fi
	done
}

# Resolve the bridge a UCI wifi-iface is attached to. Prefer the interface's
# device when it is an explicit bridge (br-lan/br-vpn); otherwise follow
# netifd's br-<network> convention.
bcw_ap_bridge() {
	_sec="$1"
	_net="$(uci -q get "wireless.$_sec.network" 2>/dev/null)"
	[ -n "$_net" ] || { echo "br-lan"; return 0; }
	_net="${_net%% *}"
	_dev="$(uci -q get "network.$_net.device" 2>/dev/null)"
	case "$_dev" in
	br-*) echo "$_dev"; return 0 ;;
	esac
	[ -n "$_dev" ] && [ -d "/sys/class/net/$_dev/bridge" ] && {
		echo "$_dev"; return 0
	}
	echo "br-$_net"
}

# Emit "bridge netdev" for every AP iface in UCI order. The first AP on a radio
# is wl<N>, later APs are wl<N>.<k>, matching broadcom.sh's set_vif mapping.
bcw_ap_bridge_map() {
	for _radio in $(uci -q show wireless 2>/dev/null | \
		sed -n 's/^wireless\.\([^.]*\)=wifi-device$/\1/p'); do
		[ "$(uci -q get "wireless.$_radio.type" 2>/dev/null)" = "broadcom" ] || continue
		[ "$(uci -q get "wireless.$_radio.disabled" 2>/dev/null)" = "1" ] && continue
		_band="$(uci -q get "wireless.$_radio.band" 2>/dev/null)"
		_ifname="$(bcw_band_to_ifname "$_band")"
		[ -n "$_ifname" ] || continue
		_unit="${_ifname#wl}"
		_pk=0
		for _sec in $(uci -q show wireless 2>/dev/null | \
			sed -n 's/^wireless\.\([^.]*\)=wifi-iface$/\1/p'); do
			[ "$(uci -q get "wireless.$_sec.device" 2>/dev/null)" = "$_radio" ] || continue
			[ "$(uci -q get "wireless.$_sec.mode" 2>/dev/null)" = "ap" ] || continue
			[ "$(uci -q get "wireless.$_sec.disabled" 2>/dev/null)" = "1" ] && continue
			if [ "$_pk" -eq 0 ]; then
				_netdev="$_ifname"
			else
				_netdev="wl${_unit}.${_pk}"
			fi
			printf '%s %s\n' "$(bcw_ap_bridge "$_sec")" "$_netdev"
			_pk=$((_pk + 1))
		done
	done
}

# Publish the multi-bridge layout the way libshared/eapd/nas expect it:
# lan_ifname/lan_ifnames for the first bridge, lan1_ifname/lan1_ifnames for the
# second, and so on, plus the virtual-BSS lists wlconf/nas consult.
bcw_security_nvram() {
	_primary="${1:-br-lan}"
	[ -d "/sys/class/net/$_primary" ] || _primary="$(bcw_lan_bridge)"
	[ -n "$_primary" ] || _primary="br-lan"

	_map="$(bcw_ap_bridge_map)"
	_bridges="$_primary"
	for _b in $(printf '%s\n' "$_map" | awk 'NF {print $1}' | awk '!seen[$0]++'); do
		[ "$_b" = "$_primary" ] && continue
		_bridges="$_bridges $_b"
	done

	_i=0
	for _br in $_bridges; do
		[ "$_i" -ge 4 ] && break
		if [ "$_i" -eq 0 ]; then
			_pref="lan"
		else
			_pref="lan${_i}"
		fi
		_devs="$(printf '%s\n' "$_map" | awk -v b="$_br" '$1==b {print $2}')"
		bcw_nvset "${_pref}_ifname" "$_br"
		bcw_nvset "${_pref}_ifnames" "$(echo $_devs)"
		_hw="$(bcw_ifmac "$_br")"
		[ -n "$_hw" ] && bcw_nvset "${_pref}_hwaddr" "$_hw"
		_i=$((_i + 1))
	done
	while [ "$_i" -lt 4 ]; do
		if [ "$_i" -eq 0 ]; then
			_pref="lan"
		else
			_pref="lan${_i}"
		fi
		bcw_nvset "${_pref}_ifname" ""
		bcw_nvset "${_pref}_ifnames" ""
		rm -f "$NVRAM_DIR/${_pref}_hwaddr" "$NVRAM_OVERRIDE_DIR/${_pref}_hwaddr"
		_i=$((_i + 1))
	done

	# Start from the live sysfs order (wl0 wl1) and append any configured
	# netdev that is not live yet (the virtual BSS before wlconf creates it).
	# Only AP BSS belong in the per-bridge lan*_ifnames lists.
	_all="$(echo $(bcw_all_wl_netdevs))"
	for _if in $(printf '%s\n' "$_map" | awk 'NF {print $2}'); do
		case " $_all " in *" $_if "*) : ;; *) _all="$_all $_if" ;; esac
	done
	_vifs=""
	for _if in $_all; do
		case "$_if" in *.*) _vifs="$_vifs $_if" ;; esac
	done
	bcw_nvset "wl_ifnames" "$(echo $_all)"
	bcw_nvset "wl_vifs" "$(echo $_vifs)"
	bcw_nvset "wl_vifnames" "$(echo $_vifs)"
	bcw_sync_wl_hwaddrs
}

# Any AP radio carrying WPA? (Open networks need neither daemon.)
bcw_any_wpa() {
	for _if in $(bcw_all_wl_netdevs); do
		[ -n "$(bcw_nvget "${_if}_akm")" ] && return 0
	done
	return 1
}

# Enslave each configured AP netdev to its UCI bridge. Netifd normally does
# this through set_vif(), but a virtual BSS can appear after that call; this
# idempotent repair covers both primary and virtual interfaces without forcing
# everything into br-lan.
bcw_ensure_ap_bridges() {
	bcw_ap_bridge_map | while read -r _br _dev; do
		[ -n "$_br" ] && [ -n "$_dev" ] || continue
		[ -d "/sys/class/net/$_dev" ] || continue
		[ -d "/sys/class/net/$_br" ] || continue
		ip link set "$_dev" up 2>/dev/null
		_cur="$(basename "$(readlink "/sys/class/net/$_dev/master" 2>/dev/null)" 2>/dev/null)"
		[ "$_cur" = "$_br" ] && continue
		[ -n "$_cur" ] && ip link set "$_dev" nomaster 2>/dev/null
		ip link set "$_dev" master "$_br" 2>/dev/null || \
			brctl addif "$_br" "$_dev" 2>/dev/null
	done
	return 0
}

bcw_eapd_ready() {
	_eapd_pid="$(pidof eapd 2>/dev/null | awk '{print $1}')"
	[ -n "$_eapd_pid" ] || return 1
	for _b in "$_bridge" $(bcw_ap_bridge_map | awk 'NF {print $1}'); do
		[ -n "$_b" ] || continue
		_idx="$(cat "/sys/class/net/$_b/ifindex" 2>/dev/null)"
		[ -n "$_idx" ] || continue
		awk -v idx="$_idx" '$4 == "886c" && $5 == idx { f = 1 } END { exit(f ? 0 : 1) }' \
			/proc/net/packet 2>/dev/null || return 1
	done
	return 0
}

bcw_wait_eapd() {
	_i=0
	while [ "$_i" -lt 10 ]; do
		bcw_eapd_ready && return 0
		sleep 1
		_i=$((_i + 1))
	done
	return 1
}

bcw_start_pair() {
	_bridge="$1"
	_eapd_stale=0
	if pidof eapd >/dev/null 2>&1; then
		_eapd_pid="$(pidof eapd | awk '{print $1}')"
		_eapd_cmd="$(tr '\0' ' ' < "/proc/$_eapd_pid/cmdline" 2>/dev/null)"
		for _if in $(bcw_all_wl_netdevs); do
			case " $_eapd_cmd " in
			*" $_if "*) : ;;
			*) _eapd_stale=1 ;;
			esac
		done
		[ -s "$BCW_RUNDIR/daemons.state" ] || _eapd_stale=1
		[ -s "$BCW_RUNDIR/daemons.netdevs" ] || _eapd_stale=1
		[ "$(bcw_wl_netdev_state)" = "$(cat "$BCW_RUNDIR/daemons.netdevs" 2>/dev/null)" ] || _eapd_stale=1
		if ! pidof nas >/dev/null 2>&1; then
			_eapd_stale=1
		else
			_nas_pid="$(pidof nas | awk '{print $1}')"
			_eapd_start="$(awk '{print $22}' "/proc/$_eapd_pid/stat" 2>/dev/null)"
			_nas_start="$(awk '{print $22}' "/proc/$_nas_pid/stat" 2>/dev/null)"
			if [ -n "$_eapd_start" ] && [ -n "$_nas_start" ] && \
			   [ "$_nas_start" -lt "$_eapd_start" ]; then
				_eapd_stale=1
			fi
		fi
	fi
	if ! pidof eapd >/dev/null 2>&1 && pidof nas >/dev/null 2>&1; then
		_eapd_stale=1
	fi
	[ "$_eapd_stale" = 1 ] && bcw_security_stop

	if ! pidof eapd >/dev/null 2>&1; then
		start-stop-daemon -S -x /usr/sbin/eapd -b -- -nas $(bcw_all_wl_netdevs) \
			>>"$BCW_RUNDIR/eapd.log" 2>&1
	fi
	if ! bcw_wait_eapd; then
		logger -t broadcom-wl "eapd did not become ready on $_bridge; not starting nas"
		return 1
	fi
	if ! pidof nas >/dev/null 2>&1; then
		start-stop-daemon -S -x /usr/sbin/nas -b -- \
			>>"$BCW_RUNDIR/nas.log" 2>&1
	fi
	_i=0
	while [ "$_i" -lt 5 ]; do
		pidof nas >/dev/null 2>&1 && break
		sleep 1
		_i=$((_i + 1))
	done
	if ! pidof nas >/dev/null 2>&1; then
		logger -t broadcom-wl "nas did not start on $_bridge"
		return 1
	fi

	bcw_daemon_mark "$_bridge"
	return 0
}

bcw_security_start() {
	_bridge="${1:-br-lan}"

	bcw_security_nvram "$_bridge"
	bcw_ensure_ap_bridges
	bcw_sync_bridge_hwaddrs

	if ! bcw_any_wpa; then
		bcw_security_stop
		return 0
	fi

	# eapd first (nas's only receive path is eapd's relay), then nas. Both
	# daemonise after initialising, so a non-zero exit is a real failure.
	# If eapd is already running but its -nas list predates a virtual BSS,
	# restart the pair so the new netdev is actually served.
	bcw_start_pair "$_bridge" || return 1

	bcw_leds apply
}

bcw_security_stop() {
	start-stop-daemon -K -x /usr/sbin/nas  >/dev/null 2>&1
	start-stop-daemon -K -x /usr/sbin/eapd >/dev/null 2>&1

	# start-stop-daemon -K only *sends* TERM. nas returns immediately, but
	# eapd unwinds its select loop over ~0.6s, so pidof still reports it for
	# a while. A caller that restarts straight away sees that pid, skips the
	# start, and ends up with nas but no eapd -- and with no 0x886c relay the
	# four-way handshake silently never completes (client shows "wrong
	# password"). So wait until they are really gone; busybox sleep is
	# integer-only here and usleep is absent, hence the 1s granularity.
	_i=0
	while [ "$_i" -lt 3 ]; do
		pidof nas >/dev/null 2>&1 || pidof eapd >/dev/null 2>&1 || break
		sleep 1
		_i=$((_i + 1))
	done
	# One that outlived the grace period only delays the restart: insist.
	for _p in $(pidof nas) $(pidof eapd); do kill -9 "$_p" 2>/dev/null; done
	bcw_security_invalidate
	return 0
}

# ---------------------------------------------------------------------------
# Network hotplug repair
# ---------------------------------------------------------------------------
#
# netifd runs /etc/hotplug.d/iface/* for *every* interface, wan included, and a
# PPPoE link flaps ifup/ifdown repeatedly while it negotiates. Everything
# eapd/nas need is keyed off the LAN bridge, so the WAN path is dangerous:
#
#   * eapd reads lan_ifname ONCE at startup and binds its ETHER_TYPE_BRCM
#     packet socket to that bridge (eapd_linux.c:eapd_brcm_open). Handing it
#     "br-wan" makes SIOCGIFINDEX fail, eapd never sees another 0x886c EAPOL
#     frame, and nas -- whose only receive path is eapd's relay -- completes no
#     handshake. The client then reports an authentication failure, i.e. "wrong
#     password", even though the passphrase is right.
#   * Killing nas on a WAN ifdown produces exactly the same symptom.
#
# So every entry point below resolves the LAN bridge *itself* and never derives
# one from $INTERFACE. Together these are the "plugging in the ISP cable breaks
# Wi-Fi" fix and the shared general guard for any user.

# The bridge the wl radios belong to. netifd names it br-<network> (default
# br-lan); prefer whichever bridge already carries a wl member, which is the
# runtime truth, and fall back to br-lan before the radios are enslaved.
bcw_lan_bridge() {
	[ -n "${BCW_LAN_BRIDGE:-}" ] && { echo "$BCW_LAN_BRIDGE"; return 0; }
	for _b in /sys/class/net/br-*; do
		[ -d "$_b/brif" ] || continue
		for _m in "$_b"/brif/wl[0-9]*; do
			[ -e "$_m" ] || continue
			case "$(basename "$_m")" in *.*) continue ;; esac
			basename "$_b"
			return 0
		done
	done
	echo "br-lan"
}

# MAC address of a live netdev, or "" when it does not exist.
bcw_ifmac() {
	[ -r "/sys/class/net/$1/address" ] && cat "/sys/class/net/$1/address"
}

# Bump the last octet by BCW_MAC_OFFSET (default 2), wrapping, OUI preserved.
# The step is 2 rather than 1 on purpose: +1 from the factory WAN MAC
# (...:44:ab here) lands on another port's address, and the point of this
# guard is to separate two *L2* domains, not to reshuffle a single switch.
bcw_mac_offset() {
	_off="${BCW_MAC_OFFSET:-2}"
	_oifs="$IFS"; IFS=':'
	# shellcheck disable=SC2086
	set -- $1
	IFS="$_oifs"
	[ $# -eq 6 ] || return 1
	_last="$(printf '%d' "0x$6")" || return 1
	printf '%s:%s:%s:%s:%s:%02x\n' "$1" "$2" "$3" "$4" "$5" \
		"$(( (_last + _off) % 256 ))"
}

# Persist a device's macaddr in /etc/config/network (netifd only applies it on
# reload, so the caller also applies it live).
bcw_uci_set_devmac() {
	command -v uci >/dev/null 2>&1 || return 0
	for _s in $(uci -q show network 2>/dev/null | \
		sed -n 's/^network\.\([^.]*\)=device$/\1/p'); do
		[ "$(uci -q get "network.$_s.name")" = "$1" ] || continue
		[ "$(uci -q get "network.$_s.macaddr")" = "$2" ] && return 0
		uci -q set "network.$_s.macaddr=$2"
		uci -q commit network
		return 0
	done
	return 0
}

# wan and the LAN bridge must not share a MAC. Users cloning a router's address
# from FreshTomato/DD-WRT typically copy the old `et0macaddr' (or just
# `CC:E1:D5:9D:44:AA') onto `wan', which collides with the shared MAC OpenWrt
# derives br-lan from on the B53 switch (all of eth0/lan1..lan4/br-lan start
# out as ...:44:aa). With both on the same switch the MAC learning table flaps
# between the LAN and WAN sides and bridged frames get black-holed. Detect it,
# move br-lan clear of wan, and leave wan alone -- the ISP PPPoE session owns
# that address.
bcw_mac_collision_guard() {
	_bridge="$1"; _wan="${2:-wan}"
	_bmac="$(bcw_ifmac "$_bridge")"; _wmac="$(bcw_ifmac "$_wan")"
	[ -n "$_bmac" ] && [ -n "$_wmac" ] || return 0
	[ "$_bmac" = "$_wmac" ] || return 0
	_new="$(bcw_mac_offset "$_bmac")" || return 0
	[ -n "$_new" ] && [ "$_new" != "$_wmac" ] || return 0
	logger -t broadcom-wl "$_bridge MAC $_bmac collides with $_wan ($_wmac); moving $_bridge to $_new"
	ip link set "$_bridge" address "$_new" 2>/dev/null
	bcw_uci_set_devmac "$_bridge" "$_new"
	return 0
}

# Keep every radio UP and a member of the LAN bridge. netifd is the owner of
# enslavement (it reports each netdev through set_vif()), so this only repairs
# a port it has dropped or left down; a membership that is already correct is a
# no-op, and nothing here can run when the bridge is absent.
bcw_ensure_bridge_member() {
	_bridge="$1"
	[ -d "/sys/class/net/$_bridge" ] || return 0
	for _if in $(bcw_all_wl_ifaces); do
		ip link set "$_if" up 2>/dev/null
		_cur="$(basename "$(readlink "/sys/class/net/$_if/master" 2>/dev/null)" 2>/dev/null)"
		[ "$_cur" = "$_bridge" ] && continue
		ip link set "$_if" master "$_bridge" 2>/dev/null || \
			brctl addif "$_bridge" "$_if" 2>/dev/null
	done
	return 0
}

# eapd marks (bridge + ifindex) it was started against.
bcw_daemon_mark() {
	_primary="${1:-br-lan}"
	: > "$BCW_RUNDIR/daemons.state"
	_seen=""
	for _b in "$_primary" $(bcw_ap_bridge_map | awk 'NF {print $1}'); do
		[ -n "$_b" ] || continue
		case " $_seen " in *" $_b "*) continue ;; esac
		_seen="$_seen $_b"
		_idx="$(cat "/sys/class/net/$_b/ifindex" 2>/dev/null)"
		printf '%s %s\n' "$_b" "$_idx" >> "$BCW_RUNDIR/daemons.state"
	done
	bcw_wl_netdev_state > "$BCW_RUNDIR/daemons.netdevs"
}

# Full repair pass for one interface event: MAC hygiene, NVRAM identity, radio
# membership, and (re)start of eapd+nas whenever their binding went stale.
# Safe to call on every event -- each step is idempotent.
bcw_security_ensure() {
	_bridge="${1:-$(bcw_lan_bridge)}"
	[ -n "$_bridge" ] || _bridge="br-lan"
	[ -n "$(bcw_all_wl_ifaces)" ] || return 0

	bcw_mac_collision_guard "$_bridge"
	bcw_security_nvram "$_bridge"
	bcw_ensure_ap_bridges

	# If eapd is alive but was started against a different bridge set, or a
	# bridge has since been recreated (new ifindex), its PF_PACKET binds are
	# stale and no EAPOL frame will ever reach nas again -- restart both.
	_state="$(cat "$BCW_RUNDIR/daemons.state" 2>/dev/null)"
	_stale=0
	_seen=""
	for _b in "$_bridge" $(bcw_ap_bridge_map | awk 'NF {print $1}'); do
		[ -n "$_b" ] || continue
		case " $_seen " in *" $_b "*) continue ;; esac
		_seen="$_seen $_b"
		_cur="$(cat "/sys/class/net/$_b/ifindex" 2>/dev/null)"
		[ -n "$_cur" ] || continue
		grep -qxF "$_b $_cur" "$BCW_RUNDIR/daemons.state" 2>/dev/null || _stale=1
	done
	[ -s "$BCW_RUNDIR/daemons.state" ] || _stale=1
	[ -s "$BCW_RUNDIR/daemons.netdevs" ] || _stale=1
	[ "$(bcw_wl_netdev_state)" = "$(cat "$BCW_RUNDIR/daemons.netdevs" 2>/dev/null)" ] || _stale=1
	if [ -n "$(pidof eapd 2>/dev/null)" ] && ! pidof nas >/dev/null 2>&1; then
		_stale=1
	fi
	if [ -n "$(pidof eapd 2>/dev/null)" ] && [ "$_stale" = 1 ]; then
		logger -t broadcom-wl \
			"eapd binding changed (${_state:-nothing}); restarting eapd+nas"
		bcw_security_stop
	fi

	bcw_security_start "$_bridge"
	return 0
}

# ---------------------------------------------------------------------------
# Defaults seeded once, from the init script
# ---------------------------------------------------------------------------

bcw_seed_defaults() {
	bcw_nvset wl_ifnames "wl0 wl1"
	bcw_nvset wl_msglevel 0x1
	bcw_nvset wl_msglevel2 0x0
	bcw_nvset lan_ifname "br-lan"
	# Keep whatever lan_ifnames already holds; make sure the radios can be
	# appended later without duplicating.
	[ -n "$(bcw_nvget lan_ifnames)" ] || bcw_nvset lan_ifnames ""
}

# ---------------------------------------------------------------------------
# netifd handler: keep exactly one
# ---------------------------------------------------------------------------
#
# netifd discovers wireless protocol handlers by globbing
# /lib/netifd/wireless/*.sh and running each one to dump its capabilities.
# Its reader loop does not stop at EOF (f.error() never leaves the null state),
# so with more than one handler script present netifd busy-spins at ~100% CPU
# and never finishes bringing up networking. Stock ships a single handler
# (mac80211.sh); installing ours alongside it makes two and triggers the bug.
#
# There is no cfg80211/mac80211 driver on this board -- ours is the only
# wireless handler that means anything here -- so move every handler except
# broadcom.sh out of the scan path. This is reversible: the files are kept
# beside the dir as <name>.sh.disabled and restored by the package prerm.

BCW_WIRELESS_DIR="${BCW_WIRELESS_DIR:-/lib/netifd/wireless}"
BCW_HANDLER_DISABLED_DIR="${BCW_HANDLER_DISABLED_DIR:-/lib/netifd}"

bcw_single_handler() {
	[ -d "$BCW_WIRELESS_DIR" ] || return 0
	for _h in "$BCW_WIRELESS_DIR"/*.sh; do
		[ -e "$_h" ] || continue
		_b="$(basename "$_h")"
		[ "$_b" = broadcom.sh ] && continue
		mv -f "$_h" "$BCW_HANDLER_DISABLED_DIR/$_b.disabled" 2>/dev/null
	done
	return 0
}

bcw_restore_handler() {
	for _h in "$BCW_HANDLER_DISABLED_DIR"/*.sh.disabled; do
		[ -e "$_h" ] || continue
		_b="$(basename "$_h")"; _b="${_b%.disabled}"
		mv -f "$_h" "$BCW_WIRELESS_DIR/$_b" 2>/dev/null
	done
	return 0
}

# ---------------------------------------------------------------------------
# libiwinfo: provide the wl-enabled build at the canonical path
# ---------------------------------------------------------------------------
#
# rpcd-mod-luci (LuCI's luci-rpc getWirelessDevices) describes the radios by
# dlopen()ing /usr/lib/libiwinfo.so* and dlsym()ing iwinfo_backend() and the
# IWINFO_*_NAMES tables. The stock libiwinfo is built with the nl80211 backend
# only, so on this cfg80211-less board every call fails and LuCI falls back to
# "Generic / unknown" with no channel, bitrate or station list.
#
# This package ships the same iwinfo built with the Broadcom `wl' backend (plus
# wext, which the wl backend delegates to). It cannot be installed at the
# canonical path directly -- that file belongs to the stock libiwinfo package,
# and a second package owning it is an apk file conflict -- so it lives in
# /usr/lib/broadcom-wl/ and the canonical name is pointed at it here, with the
# stock file moved safely aside. prerm undoes both moves.
#
# The backup name deliberately does NOT match the /usr/lib/libiwinfo.so* glob
# rpcd scans, or it would find two libraries.

BCW_IFWIN_CANON="/usr/lib/libiwinfo.so.20230701"
BCW_IFWIN_SHIPPED="broadcom-wl/libiwinfo.so.20230701"
BCW_IFWIN_BACKUP="/usr/lib/broadcom-wl/libiwinfo.so.20230701.stock"

bcw_iwinfo_install() {
	[ -e "/usr/lib/$BCW_IFWIN_SHIPPED" ] || return 0

	# Already pointing at us (init runs every boot)? Nothing to do.
	if [ -L "$BCW_IFWIN_CANON" ] && \
	   [ "$(readlink "$BCW_IFWIN_CANON" 2>/dev/null)" = "$BCW_IFWIN_SHIPPED" ]; then
		return 0
	fi

	# Move a real stock library aside, once. A symlink left over from a
	# removed package is simply replaced.
	if [ -e "$BCW_IFWIN_CANON" ] && [ ! -L "$BCW_IFWIN_CANON" ]; then
		mkdir -p "$(dirname "$BCW_IFWIN_BACKUP")"
		mv -f "$BCW_IFWIN_CANON" "$BCW_IFWIN_BACKUP" 2>/dev/null
	fi

	ln -sf "$BCW_IFWIN_SHIPPED" "$BCW_IFWIN_CANON"
}

bcw_iwinfo_restore() {
	[ -L "$BCW_IFWIN_CANON" ] && rm -f "$BCW_IFWIN_CANON"
	[ -e "$BCW_IFWIN_BACKUP" ] && mv -f "$BCW_IFWIN_BACKUP" "$BCW_IFWIN_CANON" 2>/dev/null
	return 0
}

# ---------------------------------------------------------------------------
# /etc/config/wireless repair
# ---------------------------------------------------------------------------
#
# LuCI's frequency widget calls rpcd `iwinfo freqlist'; with the stock
# nl80211-only libiwinfo that fails, and the widget then clears band, channel
# and htmode when the section is saved (this is what emptied the radios here).
# The missing `band' is what let both radios resolve to the same netdev (see
# the netifd handler). With the wl-enabled libiwinfo installed this no longer
# happens, but a config already damaged in the field has to be healed once.
#
# Also removes phantom non-broadcom wifi-device sections (the stock mac80211
# radio that `wifi config' recreates from board.json on every boot), since this
# board has no mac80211 radio once the wl driver owns the hardware.
#
# On the broadcom sections it only touches those that have neither band nor
# hwmode: an operator-set value is never overwritten, and 2g/5g is assigned by
# radio order, matching the factory default and the handler's own fallback.

bcw_radio_config_repair() {
	command -v uci >/dev/null 2>&1 || return 0
	_changed=0

	# Drop phantom wifi-devices. /etc/init.d/boot (S10) runs `wifi config',
	# which turns the stock /etc/board.json `wlan' entry -- the bcma 2.4GHz
	# radio the stock image describes as mac80211 -- into a `wifi-device' of
	# type mac80211. That happens before our S19 `handler-single' removes
	# mac80211.sh, so netifd (S20) ends up with a radio section no handler
	# claims: ignored at runtime, but it clutters UCI and LuCI's config view,
	# and reappears on every boot. We own the only radios on this board, so
	# any wifi-device that is not ours is a phantom; remove it and every
	# wifi-iface bound to it. Runs before netifd reads the config.
	for _sec in $(uci -q show wireless 2>/dev/null | \
		sed -n 's/^wireless\.\([^.]*\)=wifi-device$/\1/p'); do
		[ "$(uci -q get "wireless.$_sec.type")" = broadcom ] && continue
		for _if in $(uci -q show wireless 2>/dev/null | \
			sed -n 's/^wireless\.\([^.]*\)=wifi-iface$/\1/p'); do
			[ "$(uci -q get "wireless.$_if.device")" = "$_sec" ] || continue
			uci -q delete "wireless.$_if"
			_changed=1
		done
		uci -q delete "wireless.$_sec"
		_changed=1
		logger -t broadcom-wl "wireless.$_sec: removed phantom non-broadcom radio"
	done

	_idx=-1
	for _sec in $(uci -q show wireless 2>/dev/null | \
		sed -n 's/^wireless\.\([^.]*\)=wifi-device$/\1/p'); do
		[ "$(uci -q get "wireless.$_sec.type")" = broadcom ] || continue
		_idx=$((_idx + 1))
		[ -n "$(uci -q get "wireless.$_sec.band")" ] && continue
		[ -n "$(uci -q get "wireless.$_sec.hwmode")" ] && continue
		case "$_idx" in
		0) _band=2g ;;
		1) _band=5g ;;
		*) _band=2g ;;
		esac
		uci set "wireless.$_sec.band=$_band"
		_changed=1
		logger -t broadcom-wl "wireless.$_sec: restored missing band ($_band)"
	done
	[ "$_changed" = 1 ] && uci commit wireless
	return 0
}

# ---------------------------------------------------------------------------
# main
# ---------------------------------------------------------------------------

bcw_main() {
	case "$1" in
	apply|up|down|security-start|security-stop|net-repair|mac-guard|seed|config-repair)
		bcw_lock || return 1
		trap 'bcw_unlock' EXIT INT TERM HUP
		;;
	esac

	case "$1" in
	apply)   bcw_radio_apply "$2" ;;
	up)      bcw_radio_up "$2" ;;
	down)    bcw_radio_down "$2" ;;
	seed)    bcw_seed_defaults ;;
	handler-single)  bcw_single_handler ;;
	handler-restore) bcw_restore_handler ;;
	iwinfo-install)  bcw_iwinfo_install ;;
	iwinfo-restore)  bcw_iwinfo_restore ;;
	config-repair)   bcw_radio_config_repair ;;
	security-start) shift; bcw_security_start "$@" ;;
	security-stop)  bcw_security_stop ;;
	net-repair)     shift; bcw_security_ensure "$@" ;;
	mac-guard)      shift; bcw_mac_collision_guard "$@" ;;
	ifname)  bcw_band_to_ifname "$2" ;;
	nvset)   bcw_nvset "$2" "$3" ;;
	nvget)   bcw_nvget "$2" ;;
	*)
		echo "usage: broadcom-wl-ctl {seed|handler-single|handler-restore|iwinfo-install|iwinfo-restore|config-repair|apply <file>|up <unit>|down <unit>|security-start <if> <bridge>|security-stop|net-repair [<bridge>]|mac-guard [<bridge>] [<wan>]|ifname <band>|nvset <k> <v>|nvget <k>}" >&2
		return 1
		;;
	esac
}

[ -n "$BCW_NO_MAIN" ] || bcw_main "$@"
