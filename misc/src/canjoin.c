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
 * It then asks IsModelNeedDiskJoinSystem() whether a drive's new system
 * partitions are added to md0/md1. DSM says no when the model has
 * support_all_disks_system, which DSM Enterprise has: there
 * synostg_system_monitor adds a drive, but only one whose namespaces match
 * the dual-pool layout (SYNOStgCoreNSIsLayoutMatch). A classic drive never
 * does, so a new or replacement drive got its system partitions and the
 * "System partition join" task finished without adding them.
 *
 * With support_dual_pool off the system sits on every drive, as on any other
 * DSM, so every drive may join it and is joined as on any other DSM. With it
 * on, DSM's own answers are kept.
 *
 * Preloaded through /etc/ld.so.preload (misc addon, only when dual pool is
 * off). No libc, only weak references: a process without libsynocore or
 * libsynostoragecore loads it unchanged.
 *
 * Build: gcc -O2 -fPIC -shared -nostdlib -fno-stack-protector \
 *          -Wl,-soname,libarc_canjoin.so -o libarc_canjoin.so canjoin.c
 */

extern int SLIBCSupportDualPool(void) __attribute__((weak));
extern int SLIBCSupportRAID(void) __attribute__((weak));
extern int SLIBCSupportDualhead(void) __attribute__((weak));
extern int SLIBCSupportSysAdjust(void) __attribute__((weak));
extern int SLIBCSupportAllDisksSystem(void) __attribute__((weak));
extern int SLIBCSupportInstallOnlyDev(void) __attribute__((weak));
extern int SYNOStgCoreNSIsSysNS(const char *path) __attribute__((weak));

static int dual_pool(void)
{
    return SLIBCSupportDualPool && SLIBCSupportDualPool() > 0;
}

static int on(int (*f)(void))
{
    return f && f() != 0;
}

int SYNOStgCorePartitionCanJoinSystem(const char *path)
{
    if (dual_pool())
        return SYNOStgCoreNSIsSysNS ? SYNOStgCoreNSIsSysNS(path) : 0;
    return 1;
}

/* DSM's own test (libsynostoragecore), with support_all_disks_system left
 * out while dual pool is off. */
int IsModelNeedDiskJoinSystem(void)
{
    if (!on(SLIBCSupportRAID))
        return 0;
    if (on(SLIBCSupportDualhead) || on(SLIBCSupportSysAdjust))
        return 0;
    if (dual_pool() && on(SLIBCSupportAllDisksSystem))
        return 0;
    return !on(SLIBCSupportInstallOnlyDev);
}
