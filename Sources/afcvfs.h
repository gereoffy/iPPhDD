#ifndef AFCVFS_H
#define AFCVFS_H

#include <sqlite3.h>

/// Olvasó visszahívás: `amt` bájtot olvas `offset`-től a `buf`-ba, visszaadja az olvasott bájtok számát (hiba: -1).
typedef int (*afcvfs_read_fn)(void *ctx, void *buf, int amt, long long offset);

/// Regisztrál egy csak-olvasható SQLite VFS-t `name` néven. A fő adatbázisfájl tartalmát a
/// `readFn` szolgáltatja (a telefonról, AFC-n), minden más (WAL, SHM, zárolás) a helyi
/// fájlrendszeren, az alapértelmezett VFS-en keresztül megy.
int afcvfs_register(const char *name, afcvfs_read_fn readFn, void *ctx, long long remoteSize);

#endif
