/*
 * Copyright (C) 2026 AuxXxilium <https://github.com/AuxXxilium>
 *
 * This is free software, licensed under the MIT License.
 * See /LICENSE for more information.
 *
 * libarc_canjoin.so: classic storage on the PAS7700 (epyc7003ntb).
 *
 * libsynostoragecore asks SYNOStgCorePartitionCanJoinSystem() whether a drive
 * may hold a system partition. On DSM Enterprise it is SYNOStgCoreNSIsSysNS(),
 * true only for the system namespace of an NVMe drive. Every other drive gets
 * its partitions wiped and its system partition made anew when a pool is
 * created on it, which fails for a drive that already holds md0.
 *
 * With support_dual_pool off the system sits on every drive, as on any other
 * DSM, so every drive may join it. With it on, DSM's own answer is kept.
 *
 * Preloaded through /etc/ld.so.preload (misc addon, only when dual pool is
 * off). No libc, only weak references: a process without libsynocore or
 * libsynostoragecore loads it unchanged.
 *
 * Build: gcc -O2 -fPIC -shared -nostdlib -fno-stack-protector \
 *          -Wl,-soname,libarc_canjoin.so -o libarc_canjoin.so canjoin.c
 */

extern int SLIBCSupportDualPool(void) __attribute__((weak));
extern int SYNOStgCoreNSIsSysNS(const char *path) __attribute__((weak));

int SYNOStgCorePartitionCanJoinSystem(const char *path)
{
    if (SLIBCSupportDualPool && SLIBCSupportDualPool() > 0)
        return SYNOStgCoreNSIsSysNS ? SYNOStgCoreNSIsSysNS(path) : 0;
    return 1;
}
