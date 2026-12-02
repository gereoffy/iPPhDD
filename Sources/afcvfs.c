// Csak-olvasható SQLite VFS: a fő adatbázis lapjait egy visszahívó függvényen keresztül
// (a telefonról, igény szerint) olvassa, így a több GB-os Photos.sqlite-ot nem kell lemásolni.
#include "afcvfs.h"
#include <string.h>
#include <stdlib.h>

static sqlite3_vfs *g_base = 0;
static sqlite3_vfs g_vfs;
static afcvfs_read_fn g_read = 0;
static void *g_ctx = 0;
static sqlite3_int64 g_size = 0;

typedef struct {
    sqlite3_file base;   // kötelezően az első mező
    sqlite3_file *real;  // a helyi "helyőrző" fájl (zároláshoz és a -shm kezeléséhez)
} AfcFile;

#define REAL(f) (((AfcFile *)(f))->real)

static int fClose(sqlite3_file *f) {
    sqlite3_file *r = REAL(f);
    return (r && r->pMethods) ? r->pMethods->xClose(r) : SQLITE_OK;
}

static int fRead(sqlite3_file *f, void *buf, int amt, sqlite3_int64 off) {
    (void)f;
    if (off >= g_size) { memset(buf, 0, amt); return SQLITE_IOERR_SHORT_READ; }
    int n = g_read(g_ctx, buf, amt, off);
    if (n < 0) return SQLITE_IOERR_READ;
    if (n < amt) { memset((char *)buf + n, 0, amt - n); return SQLITE_IOERR_SHORT_READ; }
    return SQLITE_OK;
}

static int fWrite(sqlite3_file *f, const void *b, int a, sqlite3_int64 o) { (void)f; (void)b; (void)a; (void)o; return SQLITE_READONLY; }
static int fTruncate(sqlite3_file *f, sqlite3_int64 s) { (void)f; (void)s; return SQLITE_READONLY; }
static int fSync(sqlite3_file *f, int fl) { (void)f; (void)fl; return SQLITE_OK; }
static int fFileSize(sqlite3_file *f, sqlite3_int64 *p) { (void)f; *p = g_size; return SQLITE_OK; }
static int fLock(sqlite3_file *f, int l) { return REAL(f)->pMethods->xLock(REAL(f), l); }
static int fUnlock(sqlite3_file *f, int l) { return REAL(f)->pMethods->xUnlock(REAL(f), l); }
static int fCheckReserved(sqlite3_file *f, int *p) { return REAL(f)->pMethods->xCheckReservedLock(REAL(f), p); }
static int fFileControl(sqlite3_file *f, int op, void *a) {
    if (op == SQLITE_FCNTL_MMAP_SIZE || op == SQLITE_FCNTL_SIZE_HINT || op == SQLITE_FCNTL_CHUNK_SIZE) return SQLITE_NOTFOUND;
    return REAL(f)->pMethods->xFileControl(REAL(f), op, a);
}
static int fSectorSize(sqlite3_file *f) { return REAL(f)->pMethods->xSectorSize(REAL(f)); }
static int fDevChar(sqlite3_file *f) { return REAL(f)->pMethods->xDeviceCharacteristics(REAL(f)); }
static int fShmMap(sqlite3_file *f, int i, int sz, int ext, void volatile **pp) { return REAL(f)->pMethods->xShmMap(REAL(f), i, sz, ext, pp); }
static int fShmLock(sqlite3_file *f, int o, int n, int fl) { return REAL(f)->pMethods->xShmLock(REAL(f), o, n, fl); }
static void fShmBarrier(sqlite3_file *f) { REAL(f)->pMethods->xShmBarrier(REAL(f)); }
static int fShmUnmap(sqlite3_file *f, int d) { return REAL(f)->pMethods->xShmUnmap(REAL(f), d); }
static int fFetch(sqlite3_file *f, sqlite3_int64 o, int a, void **pp) { (void)f; (void)o; (void)a; *pp = 0; return SQLITE_OK; }
static int fUnfetch(sqlite3_file *f, sqlite3_int64 o, void *p) { (void)f; (void)o; (void)p; return SQLITE_OK; }

static const sqlite3_io_methods g_methods = {
    3, fClose, fRead, fWrite, fTruncate, fSync, fFileSize, fLock, fUnlock, fCheckReserved,
    fFileControl, fSectorSize, fDevChar, fShmMap, fShmLock, fShmBarrier, fShmUnmap, fFetch, fUnfetch
};

static int vOpen(sqlite3_vfs *vfs, const char *zName, sqlite3_file *f, int flags, int *outFlags) {
    (void)vfs;
    if (flags & SQLITE_OPEN_MAIN_DB) {
        AfcFile *p = (AfcFile *)f;
        p->base.pMethods = 0;
        p->real = (sqlite3_file *)&p[1];
        int rc = g_base->xOpen(g_base, zName, p->real, flags, outFlags);
        if (rc != SQLITE_OK) { p->real = 0; return rc; }
        p->base.pMethods = &g_methods;
        return SQLITE_OK;
    }
    return g_base->xOpen(g_base, zName, f, flags, outFlags);
}

int afcvfs_register(const char *name, afcvfs_read_fn readFn, void *ctx, long long remoteSize) {
    g_base = sqlite3_vfs_find(0);
    if (!g_base) return SQLITE_ERROR;
    g_read = readFn;
    g_ctx = ctx;
    g_size = remoteSize;
    g_vfs = *g_base;
    g_vfs.pNext = 0;
    g_vfs.zName = strdup(name);  // a hívó karakterlánca ideiglenes lehet
    g_vfs.szOsFile = (int)sizeof(AfcFile) + g_base->szOsFile;
    g_vfs.xOpen = vOpen;
    return sqlite3_vfs_register(&g_vfs, 0);
}
