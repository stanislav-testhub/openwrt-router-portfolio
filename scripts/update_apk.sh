#!/bin/sh
# OpenWrt 25+ APK updater
# Safe for cron and LuCI custom commands: always exits 0 unless syntax/runtime is broken.
#
# NOTE: as deployed, this file was missing its shebang line and the start
# of this comment (likely truncated during an earlier edit/transfer). It
# still ran in practice via the POSIX ENOEXEC shell fallback, but that's
# fragile — restored here. Caught during the audit that produced this repo.

set -eu

PATH='/usr/sbin:/usr/bin:/sbin:/bin'

LOCKDIR='/var/lock/update_apk.lock'
LOG_TAG='update-apk'
TMP_DIR='/tmp/update_apk'
UPDATE_LOG="${TMP_DIR}/apk-update.log"
UPGRADEABLE_LOG="${TMP_DIR}/apk-upgradeable.log"
UPGRADE_LOG="${TMP_DIR}/apk-upgrade.log"

cleanup() {
	rmdir "${LOCKDIR}" 2>/dev/null || true
}
trap cleanup EXIT INT TERM

mkdir -p "${TMP_DIR}"

log_msg() {
	level="$1"
	shift
	msg="$*"
	logger -t "${LOG_TAG}" -p "daemon.${level}" -- "${msg}" 2>/dev/null || \
		logger -t "${LOG_TAG}" -- "${level}: ${msg}"
	printf '%s\n' "${msg}"
}

if ! mkdir "${LOCKDIR}" 2>/dev/null; then
	log_msg warn 'Already running.'
	exit 0
fi

if ! command -v apk >/dev/null 2>&1; then
	log_msg err 'apk command not found.'
	exit 0
fi

log_msg info 'Starting apk update.'

if apk update >"${UPDATE_LOG}" 2>&1; then
	cat "${UPDATE_LOG}"
	log_msg info 'apk update completed.'
else
	cat "${UPDATE_LOG}"
	log_msg warn 'apk update returned non-zero; continuing to check upgradeable packages.'
fi

if apk list --upgradeable >"${UPGRADEABLE_LOG}" 2>/dev/null; then
	:
else
	: >"${UPGRADEABLE_LOG}"
fi

UPGRADEABLE_COUNT="$(grep -c '.' "${UPGRADEABLE_LOG}" 2>/dev/null || printf '0\n')"
case "${UPGRADEABLE_COUNT}" in
	''|*[!0-9]*) UPGRADEABLE_COUNT=0 ;;
esac

if [ "${UPGRADEABLE_COUNT}" -eq 0 ]; then
	log_msg info 'All packages up to date.'
	exit 0
fi

log_msg warn "${UPGRADEABLE_COUNT} package(s) upgradeable. Starting apk upgrade."
printf '=== %s package(s) available for upgrade ===\n' "${UPGRADEABLE_COUNT}"
cat "${UPGRADEABLE_LOG}"

if apk upgrade >"${UPGRADE_LOG}" 2>&1; then
	cat "${UPGRADE_LOG}"
	log_msg info 'apk upgrade completed successfully.'
else
	cat "${UPGRADE_LOG}"
	log_msg err 'apk upgrade failed.'
fi

exit 0
