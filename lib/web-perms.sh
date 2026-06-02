#!/usr/bin/env bash
# lib/web-perms.sh — make rendered web assets readable by nginx.

_web_can_use_www_data() {
  [[ ${EUID:-$(id -u)} -eq 0 ]] && grep -q '^www-data:' /etc/group 2>/dev/null
}

web_access_dir() {
  local path="$1"
  if _web_can_use_www_data; then
    chown root:www-data "$path"
    chmod 750 "$path"
  else
    chmod 755 "$path"
  fi
}

web_access_file() {
  local path="$1"
  if _web_can_use_www_data; then
    chown root:www-data "$path"
    chmod 640 "$path"
  else
    chmod 644 "$path"
  fi
}
