/*
 * iwinfo - Wireless Information Library - Broadcom wl.o Backend
 *
 *   Copyright (C) 2009 Jo-Philipp Wich <xm@subsignal.org>
 *
 * The iwinfo library is free software: you can redistribute it and/or
 * modify it under the terms of the GNU General Public License version 2
 * as published by the Free Software Foundation.
 *
 * The iwinfo library is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.
 * See the GNU General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License along
 * with the iwinfo library. If not, see http://www.gnu.org/licenses/.
 *
 * This code is based on the wlc.c utility published by OpenWrt.org .
 */

#include <sys/types.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#include "iwinfo.h"
#include "api/wext.h"
#include "../../vendor/include/wlioctl.h"
#include "api/broadcom.h"

/*
 * LuCI (and rpcd-mod-luci) address a radio by its UCI wifi-device section name
 * (radio0, radio1), not by its netdev. The nl80211 backend handles this by
 * resolving the section through its uci `path' option (nl80211_phy_idx_from_uci);
 * the wl driver has no such option, so the netifd handler records the runtime
 * section -> netdev mapping (band order is PCI probe order and must not be
 * assumed) under /var/run/broadcom-wl. Translate a section name here so that a
 * call carrying one, like the frequency widget's `iwinfo freqlist', reaches the
 * right wl<N>.
 */
static const char *wl_resolve(const char *ifname)
{
	static char netdev[IFNAMSIZ];
	char path[128];
	FILE *f;
	size_t len;

	/* A real netdev (wl0, wl0.1, ...) needs no translation. */
	if (if_nametoindex(ifname) > 0)
		return ifname;

	snprintf(path, sizeof(path), "/var/run/broadcom-wl/%s.ifname", ifname);

	if ((f = fopen(path, "r")) == NULL)
		return ifname;

	if (fgets(netdev, sizeof(netdev), f) == NULL)
	{
		fclose(f);
		return ifname;
	}

	fclose(f);

	len = strlen(netdev);
	while (len > 0 && (netdev[len - 1] == '\n' || netdev[len - 1] == '\r' ||
	                   netdev[len - 1] == ' '  || netdev[len - 1] == '\t'))
		netdev[--len] = '\0';

	return netdev[0] ? netdev : ifname;
}

static int wl_ioctl(const char *name, int cmd, void *buf, int len)
{
	struct ifreq ifr;
	wl_ioctl_t ioc;

	name = wl_resolve(name);

	/* do it */
	ioc.cmd = cmd;
	ioc.buf = buf;
	ioc.len = len;

	strncpy(ifr.ifr_name, name, IFNAMSIZ);
	ifr.ifr_data = (caddr_t) &ioc;

	return iwinfo_ioctl(SIOCDEVPRIVATE, &ifr);
}

static int wl_iovar(const char *name, const char *cmd, const char *arg,
					int arglen, void *buf, int buflen)
{
	int cmdlen = strlen(cmd) + 1;

	name = wl_resolve(name);

	memcpy(buf, cmd, cmdlen);

	if (arg && arglen > 0)
		memcpy(buf + cmdlen, arg, arglen);

	return wl_ioctl(name, WLC_GET_VAR, buf, buflen);
}

static struct wl_maclist * wl_read_assoclist(const char *ifname)
{
	struct wl_maclist *macs;
	int maclen = 4 + WL_MAX_STA_COUNT * 6;

	if (strstr(ifname, "wds"))
		return NULL;

	if ((macs = (struct wl_maclist *) malloc(maclen)) != NULL)
	{
		memset(macs, 0, maclen);
		macs->count = WL_MAX_STA_COUNT;

		if (!wl_ioctl(ifname, WLC_GET_ASSOCLIST, macs, maclen))
			return macs;

		free(macs);
	}

	return NULL;
}


static int wl_probe(const char *ifname)
{
	int magic;
	char path[128];

	ifname = wl_resolve(ifname);

	/* Only ever issue a Broadcom ioctl on an actual wl netdev. Other
	 * drivers (pppoe, ethernet, ...) share SIOCDEVPRIVATE and may return
	 * success while writing more than the 4 bytes we asked for, which
	 * corrupts the caller's stack. */
	if (strncmp(ifname, "wl", 2) != 0)
		return 0;

	snprintf(path, sizeof(path), "/sys/class/net/%s", ifname);
	if (access(path, F_OK) != 0)
		return 0;

	return (!wl_ioctl(ifname, WLC_GET_MAGIC, &magic, sizeof(magic)) &&
			(magic == WLC_IOCTL_MAGIC));
}

static void wl_close(void)
{
	/* Nop */
}

static int wl_get_mode(const char *ifname, int *buf)
{
	int ret = -1;
	int ap, infra, passive = 0;

	if ((ret = wl_ioctl(ifname, WLC_GET_AP, &ap, sizeof(ap))))
		return ret;

	if ((ret = wl_ioctl(ifname, WLC_GET_INFRA, &infra, sizeof(infra))))
		return ret;

	{ int p = 0; wl_ioctl(ifname, 48, &p, sizeof(p)); passive = p; }

	if (passive)
		*buf = IWINFO_OPMODE_MONITOR;
	else if (!infra)
		*buf = IWINFO_OPMODE_ADHOC;
	else if (ap)
		*buf = IWINFO_OPMODE_MASTER;
	else
		*buf = IWINFO_OPMODE_CLIENT;

	return 0;
}

static int wl_get_ssid(const char *ifname, char *buf)
{
	int ret = -1;
	struct {
		uint32_t SSID_len;
		unsigned char SSID[32];
	} ssid2;

	memset(&ssid2, 0, sizeof(ssid2));
	if (!(ret = wl_ioctl(ifname, WLC_GET_SSID, &ssid2, sizeof(ssid2))))
		memcpy(buf, ssid2.SSID, ssid2.SSID_len);

	return ret;
}

static int wl_get_bssid(const char *ifname, char *buf)
{
	int ret = -1;
	char bssid[6];

	if (!(ret = wl_ioctl(ifname, WLC_GET_BSSID, bssid, 6)))
		sprintf(buf, "%02X:%02X:%02X:%02X:%02X:%02X",
			(uint8_t)bssid[0], (uint8_t)bssid[1], (uint8_t)bssid[2],
			(uint8_t)bssid[3], (uint8_t)bssid[4], (uint8_t)bssid[5]
		);

	return ret;
}

/* Broadcom chanspec fields, see shared/bcmwifi/include/bcmwifi_channels.h */
#define WL_CHSPEC_BW_MASK	0x3800
#define WL_CHSPEC_BW_10		0x0800
#define WL_CHSPEC_BW_20		0x1000
#define WL_CHSPEC_BW_40		0x1800
#define WL_CHSPEC_BW_80		0x2000
#define WL_CHSPEC_BW_160	0x2800
#define WL_CHSPEC_BW_8080	0x3000
#define WL_CHSPEC_CTL_SB_MASK	0x0700
#define WL_CHSPEC_CTL_SB_SHIFT	8

static int wl_get_channel(const char *ifname, int *buf)
{
	char res[16];
	uint16_t chspec = 0;
	int chan, ctl_sb, ctl;
	int ret;
	int channel[4];	/* WLC_GET_CHANNEL returns channel_info_t (12 bytes) */

	/*
	 * For a wide channel WLC_GET_CHANNEL reports the *center* channel, but
	 * everything that consumes this (LuCI, and the same value mac80211
	 * returns) expects the control/primary channel. Derive it from the
	 * chanspec's control sideband instead.
	 */
	memset(res, 0, sizeof(res));
	if (!wl_iovar(ifname, "chanspec", NULL, 0, res, sizeof(res)))
	{
		memcpy(&chspec, res, sizeof(chspec));

		chan = chspec & 0xff;
		ctl_sb = (chspec & WL_CHSPEC_CTL_SB_MASK) >> WL_CHSPEC_CTL_SB_SHIFT;

		switch (chspec & WL_CHSPEC_BW_MASK)
		{
			case WL_CHSPEC_BW_40:
				ctl = (ctl_sb & 1) ? chan + 2 : chan - 2;
				break;

			case WL_CHSPEC_BW_80:
				ctl = chan + ((ctl_sb == 0) ? -6 : (ctl_sb == 1) ? -2 :
				              (ctl_sb == 2) ?  2 :  6);
				break;

			case WL_CHSPEC_BW_160:
				ctl = chan + ((ctl_sb == 0) ? -14 : (ctl_sb == 1) ? -10 :
				              (ctl_sb == 2) ?  -6 : (ctl_sb == 3) ?  -2 :
				              (ctl_sb == 4) ?   2 : (ctl_sb == 5) ?   6 :
				              (ctl_sb == 6) ?  10 :  14);
				break;

			default:	/* 5/10/20 MHz: channel is the control channel */
				ctl = chan;
				break;
		}

		if (ctl > 0)
		{
			*buf = ctl;
			return 0;
		}
	}

	memset(channel, 0, sizeof(channel));

	if (!(ret = wl_ioctl(ifname, WLC_GET_CHANNEL, channel, sizeof(channel))))
		*buf = channel[0];

	return ret;
}

static int wl_get_center_chan1(const char *ifname, int *buf)
{
	/* Not Supported */
	return -1;
}

static int wl_get_center_chan2(const char *ifname, int *buf)
{
	/* Not Supported */
	return -1;
}

static int wl_get_frequency(const char *ifname, int *buf)
{
	int ch = 0;

	ifname = wl_resolve(ifname);

	if (wl_get_channel(ifname, &ch))
		return -1;

	if (ch == 14)
		*buf = 2484;
	else if (ch >= 1 && ch <= 13)
		*buf = 2407 + ch * 5;
	else if (ch >= 32 && ch <= 196)
		*buf = 5000 + ch * 5;
	else if (ch > 0)
	{
		if (ch <= 14)
			*buf = (ch == 14) ? 2484 : (2407 + ch * 5);
		else
			*buf = 5000 + ch * 5;
	}
	else
		return -1;

	return 0;
}

static int wl_get_txpower(const char *ifname, int *buf)
{
	/* WLC_GET_VAR "qtxpower" */
	return wext_ops.txpower(ifname, buf);
}

static int wl_get_bitrate(const char *ifname, int *buf)
{
	int ret = -1;
	int rate = 0;

	if( !(ret = wl_ioctl(ifname, WLC_GET_RATE, &rate, sizeof(rate))) && (rate > 0))
		*buf = ((rate / 2) * 1000) + ((rate & 1) ? 500 : 0);

	return ret;
}

static int wl_get_signal(const char *ifname, int *buf)
{
	unsigned int ap, rssi, i, rssi_count;
	int ioctl_req_version = 0x2000;
	char tmp[WLC_IOCTL_MAXLEN];
	struct wl_maclist *macs = NULL;
	wl_sta_rssi_t starssi;

	memset(tmp, 0, WLC_IOCTL_MAXLEN);
	memcpy(tmp, &ioctl_req_version, sizeof(ioctl_req_version));

	wl_ioctl(ifname, WLC_GET_BSS_INFO, tmp, WLC_IOCTL_MAXLEN);

	if (!wl_ioctl(ifname, WLC_GET_AP, &ap, sizeof(ap)) && !ap)
	{
		*buf = tmp[WL_BSS_RSSI_OFFSET];
	}
	else
	{
		rssi = rssi_count = 0;

		/* Calculate average rssi from conntected stations */
		if ((macs = wl_read_assoclist(ifname)) != NULL)
		{
			for (i = 0; i < macs->count; i++)
			{
				memcpy(starssi.mac, &macs->ea[i], 6);

				if (!wl_ioctl(ifname, WLC_GET_RSSI, &starssi, 12))
				{
					rssi -= starssi.rssi;
					rssi_count++;
				}
			}

			free(macs);
		}

		*buf = (rssi == 0 || rssi_count == 0) ? 1 : -(rssi / rssi_count);
	}

	return 0;
}

static int wl_get_noise(const char *ifname, int *buf)
{
	unsigned int ap, noise;
	int ioctl_req_version = 0x2000;
	char tmp[WLC_IOCTL_MAXLEN];

	memset(tmp, 0, WLC_IOCTL_MAXLEN);
	memcpy(tmp, &ioctl_req_version, sizeof(ioctl_req_version));

	wl_ioctl(ifname, WLC_GET_BSS_INFO, tmp, WLC_IOCTL_MAXLEN);

	if ((wl_ioctl(ifname, WLC_GET_AP, &ap, sizeof(ap)) < 0) || ap)
	{
		if (wl_ioctl(ifname, WLC_GET_PHY_NOISE, &noise, sizeof(noise)) < 0)
			noise = 0;
	}
	else
	{
		noise = tmp[WL_BSS_NOISE_OFFSET];
	}

	*buf = noise;

	return 0;
}

static int wl_get_quality(const char *ifname, int *buf)
{
	ifname = wl_resolve(ifname);
	return wext_ops.quality(ifname, buf);
}

static int wl_get_quality_max(const char *ifname, int *buf)
{
	ifname = wl_resolve(ifname);
	return wext_ops.quality_max(ifname, buf);
}

static int wl_get_encryption(const char *ifname, char *buf)
{
	uint32_t wsec, wauth, wpa;
	struct iwinfo_crypto_entry *c = (struct iwinfo_crypto_entry *)buf;

	if( wl_ioctl(ifname, WLC_GET_WPA_AUTH, &wpa,   sizeof(uint32_t)) ||
	    wl_ioctl(ifname, WLC_GET_WSEC,     &wsec,  sizeof(uint32_t)) ||
		wl_ioctl(ifname, WLC_GET_AUTH,     &wauth, sizeof(uint32_t)) )
			return -1;

	switch(wsec)
	{
		case 2:
			c->pair_ciphers |= IWINFO_CIPHER_TKIP;
			break;

		case 4:
			c->pair_ciphers |= IWINFO_CIPHER_CCMP;
			break;

		case 6:
			c->pair_ciphers |= IWINFO_CIPHER_TKIP;
			c->pair_ciphers |= IWINFO_CIPHER_CCMP;
			break;
	}

	switch(wpa)
	{
		case 0:
			if (wsec && !wauth)
				c->auth_algs |= IWINFO_AUTH_OPEN;

			else if (wsec && wauth)
				c->auth_algs |= IWINFO_AUTH_SHARED;

			/* ToDo: evaluate WEP key lengths */
			c->pair_ciphers = IWINFO_CIPHER_WEP40 | IWINFO_CIPHER_WEP104;
			c->auth_suites |= IWINFO_KMGMT_NONE;
			break;

		case 2:
			c->wpa_version = 1;
			c->auth_suites |= IWINFO_KMGMT_8021x;
			break;

		case 4:
			c->wpa_version = 1;
			c->auth_suites |= IWINFO_KMGMT_PSK;
			break;

		case 32:
		case 64:
			c->wpa_version = 2;
			c->auth_suites |= IWINFO_KMGMT_8021x;
			break;

		case 66:
			c->wpa_version = 3;
			c->auth_suites |= IWINFO_KMGMT_8021x;
			break;

		case 128:
			c->wpa_version = 2;
			c->auth_suites |= IWINFO_KMGMT_PSK;
			break;

		case 132:
			c->wpa_version = 3;
			c->auth_suites |= IWINFO_KMGMT_PSK;
			break;

		default:
			break;
	}

	c->enabled = (c->wpa_version || c->auth_algs) ? 1 : 0;
	c->group_ciphers = c->pair_ciphers;

	return 0;
}

static int wl_get_phyname(const char *ifname, char *buf)
{
	char *p;

	ifname = wl_resolve(ifname);

	strcpy(buf, ifname);

	if ((p = strchr(buf, '.')) != NULL)
		*p = 0;

	return 0;
}

static int wl_get_enctype(const char *ifname, char *buf)
{
	uint32_t wsec, wpa;
	char algo[11];

	if( wl_ioctl(ifname, WLC_GET_WPA_AUTH, &wpa, sizeof(uint32_t)) ||
	    wl_ioctl(ifname, WLC_GET_WSEC, &wsec, sizeof(uint32_t)) )
			return -1;

	switch(wsec)
	{
		case 2:
			sprintf(algo, "TKIP");
			break;

		case 4:
			sprintf(algo, "CCMP");
			break;

		case 6:
			sprintf(algo, "TKIP, CCMP");
			break;
	}

	switch(wpa)
	{
		case 0:
			sprintf(buf, "%s", wsec ? "WEP" : "None");
			break;

		case 2:
			sprintf(buf, "WPA 802.1X (%s)", algo);
			break;

		case 4:
			sprintf(buf, "WPA PSK (%s)", algo);
			break;

		case 32:
			sprintf(buf, "802.1X (%s)", algo);
			break;

		case 64:
			sprintf(buf, "WPA2 802.1X (%s)", algo);
			break;

		case 66:
			sprintf(buf, "mixed WPA/WPA2 802.1X (%s)", algo);
			break;

		case 128:
			sprintf(buf, "WPA2 PSK (%s)", algo);
			break;

		case 132:
			sprintf(buf, "mixed WPA/WPA2 PSK (%s)", algo);
			break;

		default:
			sprintf(buf, "Unknown");
	}

	return 0;
}

static void wl_get_assoclist_cb(const char *ifname,
							    struct iwinfo_assoclist_entry *e)
{
	wl_sta_info_t sta = { 0 };

	if (!wl_iovar(ifname, "sta_info", (const char *)e->mac, 6, &sta, sizeof(sta)) &&
		(sta.ver >= 2))
	{
		e->inactive     = sta.idle * 1000;
		e->rx_packets   = sta.rx_ucast_pkts;
		e->tx_packets   = sta.tx_pkts;
		e->rx_rate.rate = sta.rx_rate;
		e->tx_rate.rate = sta.tx_rate;

		/* ToDo: 11n */
		e->rx_rate.mcs = -1;
		e->tx_rate.mcs = -1;
	}
}

static int wl_get_assoclist(const char *ifname, char *buf, int *len)
{
	int i, j, noise;
	int ap, infra, passive;
	char line[128];
	char macstr[18];
	char devstr[IFNAMSIZ];
	struct wl_maclist *macs;
	struct wl_sta_rssi rssi;
	struct iwinfo_assoclist_entry entry;
	FILE *arp;

	ifname = wl_resolve(ifname);

	ap = infra = passive = 0;

	wl_ioctl(ifname, WLC_GET_AP, &ap, sizeof(ap));
	wl_ioctl(ifname, WLC_GET_INFRA, &infra, sizeof(infra));
	passive = 0;

	if (wl_get_noise(ifname, &noise))
		noise = 0;

	if ((ap || infra || passive) && ((macs = wl_read_assoclist(ifname)) != NULL))
	{
		for (i = 0, j = 0; i < macs->count; i++, j += sizeof(struct iwinfo_assoclist_entry))
		{
			memset(&entry, 0, sizeof(entry));
			memcpy(rssi.mac, &macs->ea[i], 6);

			if (!wl_ioctl(ifname, WLC_GET_RSSI, &rssi, sizeof(struct wl_sta_rssi)))
				entry.signal = (rssi.rssi - 0x100);
			else
				entry.signal = 0;

			entry.noise = noise;
			memcpy(entry.mac, &macs->ea[i], 6);
			wl_get_assoclist_cb(ifname, &entry);

			memcpy(&buf[j], &entry, sizeof(entry));
		}

		*len = j;
		free(macs);
		return 0;
	}
	else if ((arp = fopen("/proc/net/arp", "r")) != NULL)
	{
		j = 0;

		while (fgets(line, sizeof(line), arp) != NULL)
		{
			if (sscanf(line, "%*s 0x%*d 0x%*d %17s %*s %s", macstr, devstr) && !strcmp(devstr, ifname))
			{
				rssi.mac[0] = strtol(&macstr[0],  NULL, 16);
				rssi.mac[1] = strtol(&macstr[3],  NULL, 16);
				rssi.mac[2] = strtol(&macstr[6],  NULL, 16);
				rssi.mac[3] = strtol(&macstr[9],  NULL, 16);
				rssi.mac[4] = strtol(&macstr[12], NULL, 16);
				rssi.mac[5] = strtol(&macstr[15], NULL, 16);

				if (!wl_ioctl(ifname, WLC_GET_RSSI, &rssi, sizeof(struct wl_sta_rssi)))
					entry.signal = (rssi.rssi - 0x100);
				else
					entry.signal = 0;

				entry.noise = noise;
				memcpy(entry.mac, rssi.mac, 6);
				memcpy(&buf[j], &entry, sizeof(entry));

				j += sizeof(entry);
			}
		}

		*len = j;
		(void) fclose(arp);
		return 0;
	}

	return -1;
}

static int wl_get_txpwrlist(const char *ifname, char *buf, int *len)
{
	struct iwinfo_txpwrlist_entry entry;
	uint8_t dbm[11] = { 0, 6, 8, 10, 12, 14, 16, 18, 20, 22, 24 };
	uint8_t mw[11]  = { 1, 3, 6, 10, 15, 25, 39, 63, 100, 158, 251 };
	int i;

	for (i = 0; i < 11; i++)
	{
		entry.dbm = dbm[i];
		entry.mw  = mw[i];
		memcpy(&buf[i*sizeof(entry)], &entry, sizeof(entry));
	}

	*len = 11 * sizeof(entry);
	return 0;
}

static int wl_get_scanlist(const char *ifname, char *buf, int *len)
{
	unsigned char *sb = NULL;
	wl_scan_results_t *res;
	wl_bss_info_t *bi;
	uint32_t i, bi_len;
	struct iwinfo_scanlist_entry *e;
	size_t entrylen = 0;
	char cache[256];
	struct stat st;
	time_t now = time(NULL);

	ifname = wl_resolve(ifname);
	snprintf(cache, sizeof(cache), "/tmp/iwinfo_scan_%s.cache", ifname);

	/* Check cache for rapid back-to-back calls */
	if (stat(cache, &st) == 0 && (now - st.st_mtime) < 15)
	{
		FILE *f = fopen(cache, "rb");
		if (f)
		{
			int c;
			size_t got = 0;
			while (got < IWINFO_BUFSIZE && (c = fgetc(f)) != EOF)
				buf[got++] = c;
			fclose(f);
			if (got > 0)
			{
				*len = got;
				return 0;
			}
		}
	}

	sb = malloc(WLC_IOCTL_MAXLEN);
	if (!sb)
		return -1;

	/* Use cached results if the driver already has a populated list. */
	memset(sb, 0, WLC_IOCTL_MAXLEN);
	*(uint32_t *)sb = WLC_IOCTL_MAXLEN;
	if (!wl_ioctl(ifname, WLC_SCAN_RESULTS, sb, WLC_IOCTL_MAXLEN) &&
	    ((wl_scan_results_t *)sb)->count > 0)
		goto have_results;

	/* Trigger a scan */
	{
		wl_scan_params_t sc;
		memset(&sc, 0, sizeof(sc));
		sc.bss_type = 2;		/* DOT11_BSSTYPE_ANY */
		sc.scan_type = 0;		/* default */
		sc.nprobes = -1;
		sc.active_time = 40;
		sc.passive_time = 110;
		sc.home_time = 45;
		sc.channel_num = 0;		/* all channels */
		wl_ioctl(ifname, WLC_SCAN, &sc, WL_SCAN_PARAMS_FIXED_SIZE);
	}

	/* Poll up to 5000ms every 250ms for scan results */
	for (int wait = 0; wait < 20; wait++)	/* up to ~5000ms */
	{
		usleep(250000);
		memset(sb, 0, WLC_IOCTL_MAXLEN);
		*(uint32_t *)sb = WLC_IOCTL_MAXLEN;
		int ret = wl_ioctl(ifname, WLC_SCAN_RESULTS, sb, WLC_IOCTL_MAXLEN);
		if (ret == 0)
		{
			res = (wl_scan_results_t *)sb;
			if (res->count > 0)
				goto have_results;
			/* If results buffer has data, might be partial */
			if (res->buflen > WL_SCAN_RESULTS_FIXED_SIZE)
				goto have_results;
		}
		/* If -EBUSY/EAGAIN, continue polling */
	}

	memset(sb, 0, WLC_IOCTL_MAXLEN);
	*(uint32_t *)sb = WLC_IOCTL_MAXLEN;
	if (wl_ioctl(ifname, WLC_SCAN_RESULTS, sb, WLC_IOCTL_MAXLEN))
	{
		free(sb);
		*len = 0;
		/* Try to use cache as last resort */
		if (stat(cache, &st) == 0)
		{
			FILE *f = fopen(cache, "rb");
			if (f)
			{
				int c;
				size_t got = 0;
				while (got < IWINFO_BUFSIZE && (c = fgetc(f)) != EOF)
					buf[got++] = c;
				fclose(f);
				if (got > 0) { *len = got; return 0; }
			}
		}
		return 0;
	}

have_results:
	res = (wl_scan_results_t *)sb;
	if (res->version != WL_BSS_INFO_VERSION && res->version != LEGACY2_WL_BSS_INFO_VERSION)
	{
		/* try anyway */
	}

	bi = res->bss_info;
	for (i = 0; i < res->count; i++)
	{
		if ((void *)bi + bi->length > (void *)sb + res->buflen)
			break;

		if ((entrylen + sizeof(struct iwinfo_scanlist_entry)) > IWINFO_BUFSIZE)
			break;

		e = (struct iwinfo_scanlist_entry *)(buf + entrylen);
		memset(e, 0, sizeof(struct iwinfo_scanlist_entry));

		memcpy(e->mac, bi->BSSID.octet, 6);
		memcpy(e->ssid, bi->SSID, bi->SSID_len < IWINFO_ESSID_MAX_SIZE ? bi->SSID_len : IWINFO_ESSID_MAX_SIZE);
		e->ssid[IWINFO_ESSID_MAX_SIZE] = '\0';

		e->mode = IWINFO_OPMODE_MASTER;

		{
			uint16_t chanspec = 0;
#if defined(WL_BSS_INFO_VERSION)
			if (bi->version >= 108)
				chanspec = bi->chanspec;
#endif
			int channel = chanspec & 0x00ff;
			int bw = chanspec & 0x3800;
			int ctl_sb = (chanspec & 0x0700) >> 8;

			if (bw == 0x1800) /* 40 */
				channel = (ctl_sb & 1) ? channel + 2 : channel - 2;
			else if (bw == 0x2000) /* 80 */
			{
				if (ctl_sb == 0) channel -= 6;
				else if (ctl_sb == 1) channel -= 2;
				else if (ctl_sb == 2) channel += 2;
				else if (ctl_sb == 3) channel += 6;
			}
			else if (bw == 0x2800) /* 160 */
			{
				if (ctl_sb == 0) channel -= 14;
				else if (ctl_sb == 1) channel -= 10;
				else if (ctl_sb == 2) channel -= 6;
				else if (ctl_sb == 3) channel -= 2;
				else if (ctl_sb == 4) channel += 2;
				else if (ctl_sb == 5) channel += 6;
				else if (ctl_sb == 6) channel += 10;
				else channel += 14;
			}

			if (channel == 0)
				channel = bi->ctl_ch;
			e->channel = (uint8_t)channel;
			if (channel <= 14)
			{
				e->band = IWINFO_BAND_24;
				e->mhz = (channel == 14) ? 2484 : (uint32_t)(2407 + channel * 5);
			}
			else
			{
				e->band = IWINFO_BAND_5;
				e->mhz = (uint32_t)(5000 + channel * 5);
			}

			e->ht_chan_info.primary_chan = e->channel;
			if (bw == 0x1800)
			{
				e->ht_chan_info.chan_width = 1;
				if (ctl_sb & 1)
					e->ht_chan_info.secondary_chan_off = 1;
				else
					e->ht_chan_info.secondary_chan_off = 3;
			}
			else if (bw == 0x2000)
			{
				e->vht_chan_info.chan_width = 1;
				e->vht_chan_info.center_chan_1 = (uint8_t)(chanspec & 0x00ff);
			}
			else if (bw == 0x2800)
			{
				e->vht_chan_info.chan_width = 2;
				e->vht_chan_info.center_chan_1 = (uint8_t)(chanspec & 0x00ff);
			}
			else
			{
				e->ht_chan_info.chan_width = 0;
				e->ht_chan_info.secondary_chan_off = 0;
			}
		}

		e->signal = (uint8_t)(bi->RSSI < 0 ? (bi->RSSI & 0xff) : (uint8_t)(-bi->RSSI));
		if ((int8_t)(e->signal) == 0 && bi->RSSI < 0)
			e->signal = (uint8_t)(-bi->RSSI);
		if (bi->RSSI >= -50) e->quality = 100;
		else if (bi->RSSI <= -100) e->quality = 0;
		else e->quality = (uint8_t)(2 * (bi->RSSI + 100));
		e->quality_max = 70;

		/* Parse IEs for WPA/RSN */
		if (bi->ie_length > 0 && bi->ie_offset > 0)
		{
			uint8_t *ie = (uint8_t *)bi + bi->ie_offset;
			uint8_t *end = ie + bi->ie_length;
			while (ie + 2 < end)
			{
				uint8_t id = ie[0];
				uint8_t len_ie = ie[1];
				if (ie + 2 + len_ie > end)
					break;
				if (id == 48 && len_ie >= 8) /* RSN */
				{
					uint8_t *rsn = ie + 2;
					e->crypto.enabled = 1;
					e->crypto.wpa_version = 2;
					if (len_ie >= 16)
					{
						uint16_t pc = rsn[8] | (rsn[9] << 8);
						uint8_t *p = rsn + 10;
						int j;
						for (j = 0; j < pc && p + 4 <= rsn + len_ie; j++)
						{
							if (p[3] == 0x04) e->crypto.pair_ciphers |= IWINFO_CIPHER_CCMP;
							else if (p[3] == 0x02) e->crypto.pair_ciphers |= IWINFO_CIPHER_TKIP;
							p += 4;
						}
						p += 2; /* group cipher count skip */
						p += 4; /* group cipher */
						if (p + 2 <= rsn + len_ie)
						{
							uint16_t akm = p[0] | (p[1] << 8);
							p += 2;
							for (j = 0; j < akm && p + 4 <= rsn + len_ie; j++)
							{
								if (p[3] == 0x02) { e->crypto.auth_suites |= IWINFO_KMGMT_PSK; e->crypto.wpa_version = 2; }
								else if (p[3] == 0x01) { e->crypto.auth_suites |= IWINFO_KMGMT_8021x; e->crypto.wpa_version = 2; }
								else if (p[3] == 0x08) { e->crypto.auth_suites |= IWINFO_KMGMT_SAE; e->crypto.wpa_version = 3; }
								p += 4;
							}
						}
					}
					e->crypto.group_ciphers = e->crypto.pair_ciphers ? e->crypto.pair_ciphers : IWINFO_CIPHER_CCMP;
				}
				else if (id == 221 && len_ie >= 8 && ie[2] == 0x00 && ie[3] == 0x50 && ie[4] == 0xf2 && ie[5] == 0x01) /* WPA */
				{
					e->crypto.enabled = 1;
					e->crypto.wpa_version = 1;
					e->crypto.group_ciphers |= IWINFO_CIPHER_TKIP;
					e->crypto.pair_ciphers |= IWINFO_CIPHER_TKIP | IWINFO_CIPHER_CCMP;
					e->crypto.auth_suites |= IWINFO_KMGMT_PSK;
				}
				ie += 2 + len_ie;
			}
		}

		if (e->crypto.enabled == 0 && (bi->capability & 0x0010))
		{
			/* WEP */
			e->crypto.enabled = 1;
			e->crypto.auth_algs |= IWINFO_AUTH_OPEN;
			e->crypto.pair_ciphers |= IWINFO_CIPHER_WEP104;
			e->crypto.group_ciphers |= IWINFO_CIPHER_WEP104;
		}

		entrylen += sizeof(struct iwinfo_scanlist_entry);
		bi_len = bi->length;
		if (bi_len < sizeof(wl_bss_info_t))
			bi_len = sizeof(wl_bss_info_t);
		bi = (wl_bss_info_t *)((uint8_t *)bi + bi_len);
	}

	*len = entrylen;
	{
		FILE *f = fopen(cache, "wb");
		if (f)
		{
			fwrite(buf, 1, entrylen, f);
			fclose(f);
		}
	}
	free(sb);
	return 0;
}

static int wl_get_freqlist(const char *ifname, char *buf, int *len)
{
	uint32_t list[WLC_IOCTL_MAXLEN / sizeof(uint32_t)];
	struct iwinfo_freqlist_entry *e = (struct iwinfo_freqlist_entry *)buf;
	int i, count;
	uint32_t ch;

	ifname = wl_resolve(ifname);

	/*
	 * WLC_GET_VALID_CHANNELS returns a wl_uint32_list: element[0] is an
	 * input capacity that must be large enough for the reply, and on return
	 * holds the count of channel numbers that follow. The driver only
	 * reports channels legal for the current country and band, which is
	 * exactly what LuCI's frequency widget needs. The wext fallback this
	 * used to delegate to always came back empty on wl, which emptied the
	 * widget's band/channel selectors and made LuCI drop them on save.
	 */
	memset(list, 0, sizeof(list));
	list[0] = ARRAY_SIZE(list) - 1;

	if (wl_ioctl(ifname, WLC_GET_VALID_CHANNELS, list, sizeof(list)))
		return -1;

	count = (int)list[0];
	if (count < 0 || count > (int)(ARRAY_SIZE(list) - 1))
		count = ARRAY_SIZE(list) - 1;

	for (i = 0; i < count; i++)
	{
		ch = list[i + 1];

		memset(e, 0, sizeof(*e));
		e->channel    = (uint8_t)ch;
		e->band       = (ch <= 14) ? IWINFO_BAND_24 : IWINFO_BAND_5;
		e->restricted = 0;
		e->flags      = 0;
		e->mhz        = (ch == 14) ? 2484 :
		                (ch <= 14) ? (uint32_t)(2407 + (int)ch * 5) :
		                             (uint32_t)(5000 + (int)ch * 5);
		e++;
	}

	*len = count * (int)sizeof(struct iwinfo_freqlist_entry);
	return 0;
}

static int wl_get_country(const char *ifname, char *buf)
{
	char ccode[WLC_CNTRY_BUF_SZ];

	if (!wl_ioctl(ifname, WLC_GET_COUNTRY, ccode, WLC_CNTRY_BUF_SZ))
	{
		/* IL0 -> World */
		if (!strcmp(ccode, "IL0"))
			sprintf(buf, "00");

		/* YU -> RS */
		else if (!strcmp(ccode, "YU"))
			sprintf(buf, "RS");

		else
			memcpy(buf, ccode, 2);

		return 0;
	}

	return -1;
}

static int wl_get_countrylist(const char *ifname, char *buf, int *len)
{
	int i, count;
	char cdata[WLC_IOCTL_MAXLEN];
	struct iwinfo_country_entry *c = (struct iwinfo_country_entry *)buf;
	wl_country_list_t *cl = (wl_country_list_t *)cdata;

	cl->buflen = sizeof(cdata);

	if (!wl_ioctl(ifname, WLC_GET_COUNTRY_LIST, cl, cl->buflen))
	{
		for (i = 0, count = 0; i < cl->count; i++, c++)
		{
			snprintf(c->ccode, sizeof(c->ccode), "%s", &cl->country_abbrev[i * WLC_CNTRY_BUF_SZ]);
			c->iso3166 = c->ccode[0] * 256 + c->ccode[1];

			/* IL0 -> World */
			if (!strcmp(c->ccode, "IL0"))
				c->iso3166 = 0x3030;

			/* YU -> RS */
			else if (!strcmp(c->ccode, "YU"))
				c->iso3166 = 0x5253;
		}

		*len = (i * sizeof(struct iwinfo_country_entry));
		return 0;
	}

	return -1;
}

static int wl_get_hwmodelist(const char *ifname, int *buf)
{
	int phytype;
	uint i, band[WLC_BAND_ALL], bands;

	if (!wl_ioctl(ifname, WLC_GET_PHYTYPE, &phytype, sizeof(phytype)) &&
		!wl_ioctl(ifname, WLC_GET_BANDLIST, band, sizeof(band)))
	{
		*buf = 0;
		switch (phytype)
		{
			case WLC_PHY_TYPE_A:
				*buf = IWINFO_80211_A;
				break;
			case WLC_PHY_TYPE_B:
				*buf = IWINFO_80211_B;
				break;
			case WLC_PHY_TYPE_AC:
				*buf |= IWINFO_80211_AC;
			case WLC_PHY_TYPE_HT:
			case WLC_PHY_TYPE_N:
				*buf |= IWINFO_80211_N;
			case WLC_PHY_TYPE_LP:
			case WLC_PHY_TYPE_G:
				bands = 0;
				for (i = 1; i <= band[0]; i++)
				{
					bands |= band[i];
				}
				if (bands & WLC_BAND_5G)
					*buf |= IWINFO_80211_A;
				if (bands & WLC_BAND_2G)
				{
					*buf |= IWINFO_80211_B;
					*buf |= IWINFO_80211_G;
				}
				break;
			default:
				return -1;
				break;
		}
			return 0;
	}
	return -1;
}

static int wl_get_htmodelist(const char *ifname, int *buf)
{
	int modes;

	if (!wl_get_hwmodelist(ifname, &modes))
	{
		*buf = 0;

		/* FIXME: determine real capabilities */

		if (modes & IWINFO_80211_N)
			*buf |= IWINFO_HTMODE_HT20 | IWINFO_HTMODE_HT40;

		if (modes & IWINFO_80211_AC)
			*buf |= IWINFO_HTMODE_VHT20 | IWINFO_HTMODE_VHT40 |
			        IWINFO_HTMODE_VHT80;

		return 0;
	}

	return -1;
}

static int wl_get_mbssid_support(const char *ifname, int *buf)
{
	wlc_rev_info_t revinfo;

	/* Multi bssid support only works on corerev >= 9 */
	if (!wl_ioctl(ifname, WLC_GET_REVINFO, &revinfo, sizeof(revinfo)))
	{
		if (revinfo.corerev >= 9)
		{
			*buf = 1;
			return 0;
		}
	}

	return -1;
}

static int wl_get_hardware_id(const char *ifname, char *buf)
{
	wlc_rev_info_t revinfo;
	struct iwinfo_hardware_id *ids = (struct iwinfo_hardware_id *)buf;

	if (wl_ioctl(ifname, WLC_GET_REVINFO, &revinfo, sizeof(revinfo)))
		return -1;

	ids->vendor_id = revinfo.vendorid;
	ids->device_id = revinfo.deviceid;
	ids->subsystem_vendor_id = revinfo.boardvendor;
	ids->subsystem_device_id = revinfo.boardid;

	return 0;
}

static int wl_get_hardware_name(const char *ifname, char *buf)
{
	struct iwinfo_hardware_id ids;

	if (wl_get_hardware_id(ifname, (char *)&ids))
		return -1;

	sprintf(buf, "Broadcom BCM%04X", ids.device_id);

	return 0;
}

static int wl_get_txpower_offset(const char *ifname, int *buf)
{
	FILE *p;
	char off[8];
	struct stat s;

	*buf = 0;

	if (!stat("/usr/sbin/nvram", &s) && (s.st_mode & S_IXUSR))
	{
		if ((p = popen("/usr/sbin/nvram get opo", "r")) != NULL)
		{
			if (fread(off, 1, sizeof(off), p))
				*buf = strtoul(off, NULL, 16);

			pclose(p);
		}
	}

	return 0;
}

static int wl_get_frequency_offset(const char *ifname, int *buf)
{
	/* Stub */
	*buf = 0;
	return -1;
}

static int wl_get_htmode(const char *ifname, int *buf)
{
	char res[64];
	uint16_t chspec = 0;
	int nmode = 0, vhtmode = 0;

	*buf = IWINFO_HTMODE_NOHT;

	memset(res, 0, sizeof(res));
	if (wl_iovar(ifname, "chanspec", NULL, 0, res, sizeof(res)))
		return -1;

	memcpy(&chspec, res, sizeof(chspec));

	if (!wl_iovar(ifname, "nmode", NULL, 0, res, sizeof(res)))
		memcpy(&nmode, res, sizeof(nmode));

	if (!wl_iovar(ifname, "vhtmode", NULL, 0, res, sizeof(res)))
		memcpy(&vhtmode, res, sizeof(vhtmode));

	switch (chspec & WL_CHSPEC_BW_MASK)
	{
		case WL_CHSPEC_BW_10:
		case WL_CHSPEC_BW_20:
			if (vhtmode)
				*buf = IWINFO_HTMODE_VHT20;
			else if (nmode)
				*buf = IWINFO_HTMODE_HT20;
			else
				*buf = IWINFO_HTMODE_NOHT;
			break;

		case WL_CHSPEC_BW_40:
			*buf = vhtmode ? IWINFO_HTMODE_VHT40 : IWINFO_HTMODE_HT40;
			break;

		case WL_CHSPEC_BW_80:
			*buf = IWINFO_HTMODE_VHT80;
			break;

		case WL_CHSPEC_BW_160:
			*buf = IWINFO_HTMODE_VHT160;
			break;

		case WL_CHSPEC_BW_8080:
			*buf = IWINFO_HTMODE_VHT80_80;
			break;

		default:
			return -1;
	}

	return 0;
}

static int wl_get_survey(const char *ifname, char *buf, int *len)
{
	/* Not supported by the wl backend */
	return -1;
}

static int wl_lookup_phy(const char *ifname, char *buf)
{
	/* Not supported by the wl backend */
	return -1;
}

static int wl_get_phy_path(const char *phyname, const char **path)
{
	/* Not supported by the wl backend */
	if (path)
		*path = NULL;

	return -1;
}

const struct iwinfo_ops wl_ops = {
	.name             = "wl",
	.probe            = wl_probe,
	.channel          = wl_get_channel,
	.center_chan1     = wl_get_center_chan1,
	.center_chan2     = wl_get_center_chan2,
	.frequency        = wl_get_frequency,
	.frequency_offset = wl_get_frequency_offset,
	.txpower          = wl_get_txpower,
	.txpower_offset   = wl_get_txpower_offset,
	.bitrate          = wl_get_bitrate,
	.signal           = wl_get_signal,
	.noise            = wl_get_noise,
	.quality          = wl_get_quality,
	.quality_max      = wl_get_quality_max,
	.mbssid_support   = wl_get_mbssid_support,
	.hwmodelist       = wl_get_hwmodelist,
	.htmodelist       = wl_get_htmodelist,
	.htmode           = wl_get_htmode,
	.mode             = wl_get_mode,
	.ssid             = wl_get_ssid,
	.bssid            = wl_get_bssid,
	.country          = wl_get_country,
	.hardware_id      = wl_get_hardware_id,
	.hardware_name    = wl_get_hardware_name,
	.encryption       = wl_get_encryption,
	.phyname          = wl_get_phyname,
	.assoclist        = wl_get_assoclist,
	.txpwrlist        = wl_get_txpwrlist,
	.scanlist         = wl_get_scanlist,
	.freqlist         = wl_get_freqlist,
	.countrylist      = wl_get_countrylist,
	.survey           = wl_get_survey,
	.lookup_phy       = wl_lookup_phy,
	.phy_path         = wl_get_phy_path,
	.close            = wl_close
};
