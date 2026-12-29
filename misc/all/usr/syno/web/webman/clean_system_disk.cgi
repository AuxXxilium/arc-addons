#!/bin/sh
#
# Copyright (C) 2025 AuxXxilium <https://github.com/AuxXxilium> and Ing <https://github.com/wjz304>
#
# This is free software, licensed under the MIT License.
# See /LICENSE for more information.
#

echo -ne "Content-type: text/plain; charset=\"UTF-8\"\r\n\r\n"

if [ -b /dev/md0 ]; then
  mkdir -p /mnt/md0
  if mount /dev/md0 /mnt/md0/; then
    rm -rf /mnt/md0/@autoupdate/*
    rm -rf /mnt/md0/upd@te/*
    rm -rf /mnt/md0/.log.junior/*
    # rmdir: were it still mounted, rm would empty the system partition.
    umount /mnt/md0/
    rmdir /mnt/md0/
    echo '{"success": true}'
  else
    echo '{"success": false}'
  fi
else
  echo '{"success": false}'
fi