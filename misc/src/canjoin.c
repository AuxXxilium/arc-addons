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
 * Expanding or migrating a pool (and adding a drive to an SSD cache) first
 * builds a "raid meta" for each of its RAIDs: RaidMetaCreateStart() makes a
 * RAID 1 (md3xx) from partition 1 of every member and mounts it, and the
 * reshape keeps its mdadm backup file there (RAIDBkpFilePathGet ->
 * RaidMetaGetMountPath). On the dual-pool layout partition 1 of a data
 * namespace is free, as the system sits on its own namespace. In classic
 * storage partition 1 is the system (md0) itself, so mdadm cannot use it and
 * every expansion stopped before it began. While dual pool is off no raid
 * meta is made or removed, and the backup file goes to a folder on the
 * system partition, which every drive holds. With it on, DSM's own functions
 * run (looked up with dlsym(RTLD_NEXT)).
 *
 * After a crash during a reshape, RAIDAssemble finds the backup file only
 * through /run/space/raid_meta/md*\/<md>_*, where the raid metas are mounted.
 * So /run/space/raid_meta/md_arc links to that folder. It is made by
 * RaidMetaStart(), which the boot-time assembly calls for the RAID on
 * partition 1 (md0 here) before it assembles the pools, and again whenever
 * a reshape asks for its backup path. RaidMetaStart() itself only ever
 * failed on md0 ("Failed to start raid meta raid=/dev/md0").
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
extern void *dlsym(void *handle, const char *symbol) __attribute__((weak));
extern int mkdir(const char *path, unsigned int mode) __attribute__((weak));
extern int symlink(const char *target, const char *path) __attribute__((weak));

#define ARC_RTLD_NEXT ((void *)-1l)

/* Where a reshape keeps its backup file while dual pool is off, and the
 * link RAIDAssemble's search (/run/space/raid_meta/md*\/<md>_*) finds it by. */
static const char raid_bkp_dir[] = "/var/lib/space/arc_raid_bkp";
static const char raid_bkp_link[] = "/run/space/raid_meta/md_arc";

static void *next_sym(const char *name)
{
    return dlsym ? dlsym(ARC_RTLD_NEXT, name) : (void *)0;
}

static void raid_bkp_prepare(void)
{
    if (!mkdir || !symlink)
        return;
    mkdir(raid_bkp_dir, 0755);
    mkdir("/run/space", 0755);
    mkdir("/run/space/raid_meta", 0755);
    symlink(raid_bkp_dir, raid_bkp_link);
}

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

/* The raid meta of a RAID (RAID_INFO *): none while dual pool is off. */
int RaidMetaCreateStart(const void *raid)
{
    int (*f)(const void *);

    if (!dual_pool())
        return 0;
    f = (int (*)(const void *))next_sym("RaidMetaCreateStart");
    return f ? f(raid) : -1;
}

int RaidMetaStopDelete(const char *raid)
{
    int (*f)(const char *);

    if (!dual_pool())
        return 0;
    f = (int (*)(const char *))next_sym("RaidMetaStopDelete");
    return f ? f(raid) : -1;
}

int RaidMetaGetMountPath(const char *raid, char *buf, int len)
{
    int (*f)(const char *, char *, int);
    int i;

    if (dual_pool()) {
        f = (int (*)(const char *, char *, int))next_sym("RaidMetaGetMountPath");
        return f ? f(raid, buf, len) : -1;
    }
    if (!raid || !buf || len < (int)sizeof(raid_bkp_dir))
        return -1;
    raid_bkp_prepare();
    for (i = 0; i < (int)sizeof(raid_bkp_dir); i++)
        buf[i] = raid_bkp_dir[i];
    return 0;
}

int RaidMetaStart(const char *raid)
{
    int (*f)(const char *);

    if (!dual_pool()) {
        raid_bkp_prepare();
        return 0;
    }
    f = (int (*)(const char *))next_sym("RaidMetaStart");
    return f ? f(raid) : -1;
}
