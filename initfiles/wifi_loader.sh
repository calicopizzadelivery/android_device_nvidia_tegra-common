#!/vendor/bin/sh

# Copyright (c) 2012-2018, NVIDIA CORPORATION. All rights reserved.
#
# NVIDIA CORPORATION and its licensors retain all intellectual property
# and proprietary rights in and to this software, related documentation
# and any modifications thereto.  Any use, reproduction, disclosure or
# distribution of this software and related documentation without an express
# license agreement from NVIDIA CORPORATION is strictly prohibited.


# vendor id defines
BRCM_SDIO=0x02d0
BRCM_PCIE=0x14e4
RTLK_PCIE=0x10ec
INTEL_PCIE=0x8086
QCA_PCIE=0x168c

perform_enumeration() {
COUNT=0;
while [ $COUNT -le 2 ]; do
	#find hardware used and assigned corresponding mmc interface used for wifi chip
	for path in /sys/bus/sdio/devices/*; do
		vendor=$(cat $path/vendor)
		if [ "$vendor" = "$BRCM_SDIO" ]; then
			device=$(cat $path/device)
			/vendor/bin/log -t "wifiloader" -p i "WiFi SDIO VendorID: $vendor, DeviceID: $device"
			return;
		fi
	done
	for path in /sys/bus/pci/devices/*; do
		# Network controllers only: PCI class 0x0280, any programming
		# interface. The vendor alone also matches the Nano's own
		# Ethernet, which is a Realtek too -- 10ec:8168, class 0x020000,
		# at 02:00.0 -- so with a card this list did not know in the
		# M.2 slot, the loader reported "WiFi PCIE VendorID: 0x10ec,
		# DeviceID: 0x8168" and loaded nothing (a QCA6174, 5 December).
		# The RTL8822CE and the QCA6174 both enumerate as 0x028000 on
		# this board, and bcmdhd, bcmdhd_pcie and brcmfmac bind no
		# other class; the 8265 has not been fitted since this went in.
		# Read before the vendor, so a skipped device leaves no $vendor.
		case "$(cat $path/class)" in
		0x0280??) ;;
		*) continue ;;
		esac
		vendor=$(cat $path/vendor)
		if [ "$vendor" = "$BRCM_PCIE" -o "$vendor" = "$RTLK_PCIE" \
		     -o "$vendor" = "$INTEL_PCIE" \
		     -o "$vendor" = "$QCA_PCIE" ]; then
			device=$(cat $path/device)
			/vendor/bin/log -t "wifiloader" -p i "WiFi PCIE VendorID: $vendor, DeviceID: $device"
			return;
		fi
	done
	/vendor/bin/log -t "wifiloader" -p e "WiFi card is not available! try $COUNT"
	sleep 2
	COUNT=$(($COUNT+1))
done
# Nothing matched. Clear what the loops read last: the caller tests only
# $vendor, and a leftover one -- from an SDIO device, or a network controller
# of a vendor not listed above -- would send load_modules after a card that
# is not there, with $device unset.
vendor=
device=
}

# foster's lkm_loader_target.sh has already loaded Cypress's stack by now: it
# keys off the device tree saying the Broadcom slot exists, not off a Broadcom
# card being in it. cy_cfg80211 is a fork of cfg80211 and claims the same
# symbols, so the kernel's own cfg80211 is refused --
#   cfg80211: exports duplicate symbol ... (owned by cy_cfg80211)
# -- and no driver built against the kernel's cfg80211 can load, SoftMAC or
# FullMAC: every symbol it needs "disagrees about version" with the fork's.
# Put it back. Safe because brcmfmac sits at refcount 0 with no Broadcom card
# bound to it; if one were fitted, the branches that call this would not be
# running.
unload_cypress_stack() {
	for m in brcmfmac brcmutil cy_cfg80211 compat; do
		if lsmod | grep -q "^$m "; then
			/vendor/bin/log -t "wifiloader" -p i "unload $m (Cypress stack, no Broadcom card)"
			rmmod $m 2>/dev/null
		fi
	done
}

# load_module NAME [PARAM=VALUE ...]
#
# A failure is logged rather than swallowed: in a chain like ath, ath10k_core,
# ath10k_pci one refused insmod makes every later one fail on unknown symbols,
# and without this the only trace is in dmesg.
load_module() {
	m=$1
	shift
	if [ -e /vendor/lib/modules/$m.ko ]; then
		/vendor/bin/log -t "wifiloader" -p i "load $m module $*"
		err=$(insmod /vendor/lib/modules/$m.ko "$@" 2>&1) ||
			/vendor/bin/log -t "wifiloader" -p e "insmod $m failed: $err"
	else
		/vendor/bin/log -t "wifiloader" -p e "missing $m.ko"
	fi
}

load_modules() {
COUNT=0;
if [ -e /vendor/lib/modules/bluedroid_pm.ko ]; then
	/vendor/bin/log -t "wifiloader" -p i "Bluedroid_pm driver compiled as module"
	while [ $COUNT -le 5 ]; do
		if [ '1' -eq `lsmod | grep -c bluedroid_pm` ]; then
			/vendor/bin/log -t "wifiloader" -p i "Bluedroid_pm driver loaded at $COUNT iteration"
			break
		fi
		sleep 1
		COUNT=$(($COUNT+1))
		if [ $COUNT -eq 5 ]; then
			/vendor/bin/log -t "wifiloader" -p e "Failed to detect Bluedroid_pm driver load"
		fi
	done
fi

if [ $device = "0x4354" ]; then
	if [ -e /vendor/lib/modules/bcmdhd.ko ]; then
		/vendor/bin/log -t "wifiloader" -p i "load bcmdhd module"
		insmod /vendor/lib/modules/bcmdhd.ko
	fi
elif [ $device = "0x4355" -o $device = "0x43ef" ]; then
	if [ -e /vendor/lib/modules/bcmdhd_pcie.ko ]; then
		/vendor/bin/log -t "wifiloader" -p i "load bcmdhd_pcie module"
		insmod /vendor/lib/modules/bcmdhd_pcie.ko
	fi
elif [ "$vendor" = "$INTEL_PCIE" ]; then
	# Intel Wireless-AC, 8260/8265 among them. Matched on the vendor rather
	# than the device: one driver covers the whole family, and the 8265
	# alone answers to several ids (0x24fd with four subsystems, 0x24f3).
	unload_cypress_stack

	# iwlmvm is SoftMAC, unlike every other radio this tree carries, so the
	# stack has to go in underneath it in order: cfg80211, mac80211,
	# iwlwifi, then the operating mode. Firmware comes from
	# /vendor/firmware/iwlwifi-8265-*.ucode (vendor/jetson-tv/Firmware).
	for m in cfg80211 mac80211 iwlwifi iwlmvm; do
		if [ -e /vendor/lib/modules/$m.ko ]; then
			/vendor/bin/log -t "wifiloader" -p i "load $m module"
			insmod /vendor/lib/modules/$m.ko 2>/dev/null
		else
			/vendor/bin/log -t "wifiloader" -p e "missing $m.ko"
		fi
	done
elif [ $device = "0xc822" ]; then
	# RTL8822CE. Built against the kernel's cfg80211 like iwlwifi, so the
	# Cypress fork has to go first here too; this branch used to skip that,
	# on the wrong assumption that nothing loads a cfg80211 when no Broadcom
	# card is fitted, and the insmod then failed on every cfg80211 symbol.
	#
	# The probe also needs /vendor/firmware/rtl8822_setting.bin: NVIDIA build
	# this driver with CONFIG_HEXFILE_CHANNEL_PLAN, which makes the channel
	# plan file mandatory, and without it the probe fails silently at the
	# driver's default log level. It comes from the L4T r32 package; porg's
	# device.mk installs it. The Wi-Fi firmware itself is compiled into the
	# module.
	#
	# rtw_ips_mode=0: no inactive power save. With it on, the chip is
	# powered down a few seconds after the interface goes down, and when
	# that happens after the TX rings have carried traffic -- Wi-Fi turned
	# off and on in Settings -- the card comes back reading buffer
	# addresses that are no longer mapped: an SMMU fault on the PCIe read
	# ("csr_afir: EMEM decode error"), REG_TXDMA_STATUS stuck at 0xcc00,
	# and nothing transmitted for as long as it was watched, minutes. The
	# association and keys still succeed, so it looks like a DHCP problem.
	# Realtek's own hal_init comment describes the same class of bug ("For
	# FW IPS, only HW Ring is resetted. It cause Tx DMA errors."). The
	# box is mains-powered; IPS saves nothing worth this.
	#
	# rtk_btusb is the Bluetooth half, which is a separate USB device
	# (0bda:c822, or 13d3:3549 on AzureWave's module). This kernel's btusb
	# ignores both on purpose -- BTUSB_IGNORE, from "arm64: configs: Enable
	# RTL8822CE BT driver" -- and leaves them to Realtek's own driver, which
	# nothing else on porg loads: lkm_loader_target.sh only modprobes btusb.
	# It patches the controller from /vendor/firmware/rtl8822cu_fw and
	# rtl8822cu_config, installed by the same makefile as the setting file.
	unload_cypress_stack
	load_module cfg80211
	load_module rtl8822ce rtw_ips_mode=0
	load_module rtk_btusb
elif [ "$vendor" = "$QCA_PCIE" -a "$device" = "0x003e" ]; then
	# QCA6174: the Killer 1535 (subsystem 1a56:1535) among others. ath10k
	# sits on mac80211 like iwlmvm and is built against the kernel's
	# cfg80211, so the Cypress fork goes first here too. Then the stack in
	# dependency order, since insmod resolves none of it: cfg80211,
	# mac80211, ath (ATH_COMMON, which ATH10K selects: the regulatory and
	# key code shared by the Atheros drivers), ath10k_core, ath10k_pci.
	#
	# The probe only queues the firmware load. ath10k_core fetches it from
	# its own workqueue, so it reaches ueventd by the fallback, as the
	# 8265's ucode does. hw3.0 and hw3.2 silicon both read
	# /vendor/firmware/ath10k/QCA6174/hw3.0/. The driver asks for
	# firmware-6.bin first (our kernel fork backports that attempt; as
	# forked, 4.9 began at firmware-5.bin), and for the board data in
	# board-2.bin under "bus=pci,vendor=168c,device=003e,
	# subsystem-vendor=1a56,subsystem-device=1535" before board.bin.
	#
	# The Bluetooth half is a separate USB device, 0cf3:e300, and loads no
	# module here: lkm_loader_target.sh already modprobes btusb, which
	# takes it as QCA ROME 3.2 and patches it from /vendor/firmware/qca/
	# rampatch_usb_00000302.bin and nvm_usb_00000302.bin. Without them it
	# logs "failed to request rampatch file ... (-11)", and since btusb
	# runs that setup on every open (setup_on_usb), hci0 cannot be opened.
	#
	# What it does need is the property below. Patched, the controller
	# answers one of Android's vendor commands, LE_ADV_FILTER's "read
	# extended features", with the vendor bits missing from the opcode
	# (0x0157 for 0xfd57), and the stack aborts on the mismatch --
	# "Waiting for LE_ADV_FILTER(0xfd57), got Unknown OpCode(0x0157)" --
	# and crash-loops. init.comms.rc keeps the stack off this controller's
	# vendor commands on this value, and says why it is all of them; Linux's
	# BlueZ never sends them, which is why the firmware works there.
	unload_cypress_stack
	load_module cfg80211
	load_module mac80211
	load_module ath
	load_module ath10k_core
	load_module ath10k_pci
	setprop vendor.jetsontv.wifi.card qca6174
fi
}

# Actually run them. Upstream defines both functions and calls neither, so no
# card of any kind was ever enumerated and no module ever inserted -- the
# script only logged the failure below and went on to the symlinks. Guarded on
# $vendor because load_modules tests $device, which perform_enumeration sets.
perform_enumeration
if [ -n "$vendor" ]; then
	load_modules
else
	/vendor/bin/log -t "wifiloader" -p e "WiFi auto card detection fail"
fi


if [ "`cat /proc/device-tree/brcmfmac_pcie_wlan/status`" = "okay" ]; then
       ln -sf /sys/module/brcmfmac/parameters/alternative_fw_path /data/vendor/wifi/fw_path
       ln -sf /sys/module/brcmfmac/parameters/alternative_fw_path /data/vendor/wifi/op_mode
elif [ "`cat /proc/device-tree/bcmdhd_wlan/status`" = "okay" ]; then
       ln -sf /sys/module/bcmdhd/parameters/firmware_path /data/vendor/wifi/fw_path
       ln -sf /sys/module/bcmdhd/parameters/op_mode /data/vendor/wifi/op_mode
else
       touch /data/vendor/wifi/fw_path
       touch /data/vendor/wifi/op_mode
fi
       chmod 0660 /data/vendor/wifi/fw_path
       chmod 0660 /data/vendor/wifi/op_mode
       chown wifi:wifi /data/vendor/wifi/fw_path
       chown wifi:wifi /data/vendor/wifi/op_mode
