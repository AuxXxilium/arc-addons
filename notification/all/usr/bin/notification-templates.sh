#!/usr/bin/env bash
#
# Copyright (C) 2026 AuxXxilium <https://github.com/AuxXxilium> and Ing <https://github.com/wjz304>
#
# This is free software, licensed under the MIT License.
# See /LICENSE for more information.
#
# DSM's "arc" notification category, which everything that sends to DSM's own
# notifications goes through: the notification daemon, its --send for Arc
# Control's alerts, and Arc Control itself on a loader built before this.
#
#   arc_notify          %NOTIFICATION%
#   arc_notify_subject  %NOTIFICATION% as the line, %SUBJECT% in Details
#
# In Synology's format: Category, Level, Title (the event name; variables are
# not filled in there), Desktop, Subject, then the mail body. What DSM 7.4
# shows, tested: %NOTIFICATION% in the bell and as the subject of Details,
# always with a "." after it, whatever Desktop says, and %SUBJECT% below it.
# Without a Subject there is no "Details"; without a Title, Details showed
# the tag as the category.
#
# Run before the daemon starts, after revert: a loader that still had the
# notify addon, which registered this before it was merged in here, removes
# the category on the first boot without it.
#
#   notification-templates.sh      register the category
#   notification-templates.sh -r   remove it

TEXTS_PATH="/usr/local/share/notification/arc"
CACHE_PATH="/var/cache/texts/arc"

if [ "${1}" = "-r" ]; then
  [ -d "${TEXTS_PATH}" ] && rm -rf "${TEXTS_PATH}"
  [ -d "${CACHE_PATH}" ] && rm -rf "${CACHE_PATH}"
  /usr/syno/bin/notification_utils --remove_category_db_file arc
  /usr/syno/bin/notification_utils --sync_setting_db
  exit 0
fi

# Registered means: the texts are in DSM's cache, and DSM's category db
# lists both tags. Without them the bell shows the bare tag and the variables
# as JSON ("arc_notify_subject" {"%DATE%":...}). Checked after every try,
# because each step used to fail without a word (and systemd ignores this
# step's result, so the daemon starts either way).
DB="/var/cache/texts/notification_category.db"
registered() {
  for L in "${CACHE_PATH}"/*/mails; do
    [ -f "${L}" ] || return 1
    grep -q '^\[arc_notify_subject\]' "${L}" || return 1
  done
  [ -f "${CACHE_PATH}/enu/mails" ] || return 1
  if command -v sqlite3 >/dev/null 2>&1 && [ -f "${DB}" ]; then
    [ "$(sqlite3 "${DB}" "select count(*) from category where source='arc' and tag in ('arc_notify','arc_notify_subject')" 2>/dev/null)" = "2" ] || return 1
  fi
  return 0
}

register() {
  for F in $(LC_ALL=C printf '%s\n' /usr/syno/synoman/webman/texts/* | sort -V); do
    [ ! -e "${F}" ] && continue
    NAME=$(basename "${F}")
    rm -rf "${TEXTS_PATH}/${NAME}"
    mkdir -p "${TEXTS_PATH}/${NAME}"
    echo -en '[arc_notify]\nCategory: System\nLevel: NOTIFICATION_INFO\nTitle: Loader notification\nDesktop: %NOTIFICATION%\nSubject: %NOTIFICATION%\n\n%NOTIFICATION%\n\nFrom %HOSTNAME%\n\n\n' >>"${TEXTS_PATH}/${NAME}/mails"
    echo -en '[arc_notify_subject]\nCategory: System\nLevel: NOTIFICATION_INFO\nTitle: Loader notification\nDesktop: %SUBJECT%\nSubject: %SUBJECT%\n\n%SUBJECT%\n\nFrom %HOSTNAME%\n\n\n' >>"${TEXTS_PATH}/${NAME}/mails"
  done
  /bin/rm -rf "${CACHE_PATH}"
  /bin/mkdir -p /var/cache/texts
  /bin/rsync -ar "${TEXTS_PATH}/" "${CACHE_PATH}" || echo "notification-templates: copying the texts to ${CACHE_PATH} failed"
  /usr/syno/bin/notification_utils --remove_category_db_file arc
  /usr/syno/bin/notification_utils --gen_category_db_file arc enu || echo "notification-templates: gen_category_db_file failed ($?)"
  /usr/syno/bin/notification_utils --sync_setting_db || echo "notification-templates: sync_setting_db failed ($?)"
}

for TRY in 1 2 3; do
  register
  if registered; then
    echo "notification-templates: arc category registered (try ${TRY})"
    exit 0
  fi
  echo "notification-templates: arc category not registered after try ${TRY}"
  [ "${TRY}" -lt 3 ] && sleep 5
done
echo "notification-templates: giving up, DSM will show Arc's notifications as raw text"
exit 1
