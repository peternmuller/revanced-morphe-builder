#!/system/bin/sh
export MODULE_HOT_INSTALL_REQUEST="true"
MODDIR="$MODPATH" . "$MODPATH/utils.sh"

ui_print ""
if [ -n "$MODULE_ARCH" ] && [ "$MODULE_ARCH" != "$ARCH" ]; then
	abort "ERROR: Wrong arch
Your device: $ARCH
Module: $MODULE_ARCH"
fi
if [ "$ARCH" = "arm" ]; then
	ARCH_LIB=armeabi-v7a
elif [ "$ARCH" = "arm64" ]; then
	ARCH_LIB=arm64-v8a
elif [ "$ARCH" = "x86" ]; then
	ARCH_LIB=x86
elif [ "$ARCH" = "x64" ]; then
	ARCH_LIB=x86_64
else abort "ERROR: unreachable: ${ARCH}"; fi

set_perm_recursive "$MODPATH/bin" 0 0 0755 0777

umount_all

IS_SYSTEM_APP=false
UPDATED_SYSTEM_APP=false
if ! OP=$(dumpsys package "$PKG_NAME") || [ -z "$OP" ]; then
	if pmex install-existing "$PKG_NAME" >/dev/null 2>&1; then
		pmex uninstall-system-updates "$PKG_NAME" >/dev/null 2>&1
		IS_SYSTEM_APP=true
	fi
else
	PKG_FLAGS=$(echo "$OP" | grep -m1 pkgFlags)
	if echo "$PKG_FLAGS" | grep -Fq ' SYSTEM '; then
		IS_SYSTEM_APP=true
		if echo "$PKG_FLAGS" | grep -Fq ' UPDATED_SYSTEM_APP '; then
			UPDATED_SYSTEM_APP=true
			ui_print "* $PKG_NAME is an updated system app"
		else
			ui_print "* $PKG_NAME is a system app"
		fi
	fi
fi

INS=true
if BASEPATH=$(get_basepath); then
	VERSION=$(get_app_version)
	if [ "$VERSION" ] && [ "$VERSION" = "$PKG_VER" ]; then
		ui_print "* $PKG_NAME is up-to-date ($VERSION)"
		INS=false
	elif [ ! -f "$MODPATH/stock/base.apk" ]; then
		ui_print "ERROR: Version mismatch
			installed: '$VERSION'
			module:    '$PKG_VER'"
		abort
	fi
fi

install() {
	if [ ! -f "$MODPATH/stock/base.apk" ]; then
		abort "ERROR: Stock $PKG_NAME apk was not found"
	fi
	install_err=""
	VERIF1=$(settings get global verifier_verify_adb_installs)
	VERIF2=$(settings get global package_verifier_enable)
	restore_verifiers() {
		if [ "$VERIF1" = "null" ] || [ -z "$VERIF1" ]; then
			settings delete global verifier_verify_adb_installs >/dev/null 2>&1 || :
		else
			settings put global verifier_verify_adb_installs "$VERIF1" >/dev/null 2>&1 || :
		fi
		if [ "$VERIF2" = "null" ] || [ -z "$VERIF2" ]; then
			settings delete global package_verifier_enable >/dev/null 2>&1 || :
		else
			settings put global package_verifier_enable "$VERIF2" >/dev/null 2>&1 || :
		fi
	}
	trap restore_verifiers EXIT INT TERM
	settings put global verifier_verify_adb_installs 0
	settings put global package_verifier_enable 0

	SZ=$(stat -c "%s" "$MODPATH"/stock/*.apk | awk '{sum += $0} END {print sum}')
	for IT in 1 2; do
		ui_print "* Updating $PKG_NAME to $PKG_VER"
		if ! SES=$(pmex install-create --user 0 -i com.android.vending -r -S "$SZ"); then
			ui_print "ERROR: install-create failed"
			install_err="$SES"
			break
		fi
		SES=${SES#*[} SES=${SES%]*}

		for apki in "$MODPATH/stock"/*.apk; do
			set_perm "${apki}" 1000 1000 644 u:object_r:apk_data_file:s0
			if ! op=$(pmex install-write -S "$SZ" "$SES" "$(basename "${apki}")" "${apki}"); then
				ui_print "ERROR: install-write failed"
				install_err="$op"
				break
			fi
		done
		if [ "$install_err" ]; then break; fi

		if ! op=$(pmex install-commit "$SES"); then
			ui_print "$op"
			if echo "$op" | grep -q -e INSTALL_FAILED_VERSION_DOWNGRADE -e INSTALL_FAILED_UPDATE_INCOMPATIBLE -e INSTALL_FAILED_DUPLICATE; then
				if [ "$IS_SYSTEM_APP" = true ] && [ "$UPDATED_SYSTEM_APP" = false ]; then
					if ! BASEPATH=$(get_basepath); then
						install_err="ERROR: basepath failed."
						break
					fi
					ui_print "* Debloating $BASEPATH"

					mkdir -p /data/adb/rvpnm/empty /data/adb/post-fs-data.d
					chcon u:object_r:system_file:s0 /data/adb/rvpnm/empty
					P="/data/adb/post-fs-data.d/$PKG_NAME-uninstall.sh"
					echo "mount -o bind /data/adb/rvpnm/empty ${BASEPATH}" >"$P"
					chmod +x "$P"

					ui_print "* Created the uninstall script."
					ui_print ""
					ui_print "* Reboot and reflash the module!"
					install_err=" "
					break
				fi

				if [ "$UPDATED_SYSTEM_APP" = true ]; then
					ui_print "* Uninstalling updated system app..."
					if ! op=$(pmex uninstall-system-updates "$PKG_NAME" 2>&1); then
						ui_print "$op"
					else
						UPDATED_SYSTEM_APP=false
					fi
				else
					ui_print "* Uninstalling user app..."
					if ! op=$(pmex uninstall --user 0 "$PKG_NAME"); then
						ui_print "$op"
					fi
				fi

				if [ $IT = 2 ]; then
					install_err="ERROR: uninstall failed."
					break
				fi
				continue
			fi
			ui_print "ERROR: install-commit failed"
			install_err="$op"
			break
		fi
		if BASEPATH=$(get_basepath); then
			:
		else
			install_err=" "
			break
		fi
		break
	done
	restore_verifiers
	trap - EXIT INT TERM
	if [ "$install_err" ]; then
		abort "$install_err"
	fi
}
if [ $INS = true ] && ! install; then abort; fi
BASEPATHLIB=${BASEPATH}/lib/${ARCH}
if [ $INS = true ] || [ -z "$(ls -A1 "$BASEPATHLIB")" ]; then
	ui_print "* Extracting native libs"
	if [ ! -d "$BASEPATHLIB" ]; then mkdir -p "$BASEPATHLIB"; else rm -f "$BASEPATHLIB"/* >/dev/null 2>&1 || :; fi
	if op=$(unzip -o -j "$MODPATH/stock/base.apk" "lib/${ARCH_LIB}/*" -d "$BASEPATHLIB" 2>&1); then
		set_perm_recursive "${BASEPATH}/lib" 1000 1000 755 755 u:object_r:apk_data_file:s0
	else
		echo >&2 "ERROR: extracting native libs failed: '$op'"
	fi
fi

set_perm "$MODPATH/base.apk" 1000 1000 644 u:object_r:apk_data_file:s0

ui_print "* Mounting $PKG_NAME"
# move out the apk from /data/adb/modules/.. to /data/adb/rvpnm to not trip some root detections
mkdir -p "/data/adb/rvpnm"
mv -f "$MODPATH/base.apk" "$RVPATH"

if ! op=$(su -M -c mount -o bind "$RVPATH" "$BASEPATH/base.apk" 2>&1); then
	ui_print "ERROR: Mount failed!"
	ui_print "$op"
fi
am force-stop "$PKG_NAME"

ui_print "* Optimizing $PKG_NAME"
cmd package compile -m speed-profile -f "$PKG_NAME" >/dev/null 2>&1
# nohup cmd package compile -m speed-profile -f "$PKG_NAME" >/dev/null 2>&1

if [ "$KSU" ]; then
	DUMPSYS=$(dumpsys package "$PKG_NAME" 2>&1)
	UID=$(echo "$DUMPSYS" | grep -m1 uid=)
	UID=${UID#*=} UID=${UID%% *}
	if [ -z "$UID" ]; then
		UID=$(echo "$DUMPSYS" | grep -m1 userId=)
		UID=${UID#*=} UID=${UID%% *}
	fi
	if [ "$UID" ]; then
		if ! OP=$("${MODPATH:?}/bin/$ARCH/ksu_profile" "$UID" "$PKG_NAME" 2>&1); then
			ui_print "  $OP"
			ui_print "  * In your root manager app,"
			ui_print "    disable 'Unmount modules' for $PKG_NAME"
		fi
	else
		ui_print "ERROR: UID could not be found for $PKG_NAME"
	fi
fi

rm -rf "${MODPATH:?}/bin" "$MODPATH/stock/"
cp -f "$MODPATH/module.prop" "$MODPATH/module.prop.orig"

ui_print "* Done. No need to reboot."
ui_print "  by peternmuller (github.com/peternmuller)"
ui_print " "
