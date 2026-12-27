// Slab uses UTF-8 paths, binary byte streams and 64-bit file offsets.
#include <windows.h>
#include <direct.h>
#include <fcntl.h>
#include <io.h>
#include <stdint.h>
#include <sys/stat.h>

static int wide(const char *path, wchar_t *out) {
    return MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, path, -1, out, 32768);
}

int slab_file_open(const char *path, int flags, ...) {
    wchar_t w[32768];
    if (!wide(path, w)) return -1;
    return _wopen(w, flags | _O_BINARY, _S_IREAD | _S_IWRITE);
}

intptr_t slab_read(int fd, void *p, size_t n) {
    return _read(fd, p, n > INT_MAX ? INT_MAX : (unsigned)n);
}

intptr_t slab_write(int fd, const void *p, size_t n) {
    return _write(fd, p, n > INT_MAX ? INT_MAX : (unsigned)n);
}

int slab_mkdir(const char *path, unsigned mode) {
    wchar_t w[32768];
    return wide(path, w) ? _wmkdir(w) : -1;
}

struct FileInfo { uint32_t mode; int64_t size, sec, nsec; };
int slab_stat(const char *path, struct FileInfo *info) {
    wchar_t w[32768];
    struct _stat64 s;
    if (!wide(path, w) || _wstat64(w, &s)) return -1;
    *info = (struct FileInfo){s.st_mode, s.st_size, s.st_mtime, 0};
    return 0;
}

struct Entry { unsigned char type; char name[1024]; };
struct Directory {
    HANDLE handle;
    WIN32_FIND_DATAW data;
    int first;
    struct Entry entry;
};

struct Directory *slab_opendir(const char *path) {
    wchar_t w[32768];
    int n = wide(path, w);
    if (!n || n + 2 > 32768) return NULL;
    wcscpy(w + n - 1, L"\\*");
    struct Directory *d = malloc(sizeof(*d));
    if (!d) return NULL;
    d->handle = FindFirstFileW(w, &d->data);
    if (d->handle == INVALID_HANDLE_VALUE) {
        free(d);
        return NULL;
    }
    d->first = 1;
    return d;
}

struct Entry *slab_readdir(struct Directory *d) {
    while (d->first || FindNextFileW(d->handle, &d->data)) {
        d->first = 0;
        DWORD attr = d->data.dwFileAttributes;
        d->entry.type = attr & FILE_ATTRIBUTE_REPARSE_POINT ? 10 :
                        attr & FILE_ATTRIBUTE_DIRECTORY ? 4 : 8;
        if (WideCharToMultiByte(CP_UTF8, 0, d->data.cFileName, -1,
                                d->entry.name, sizeof(d->entry.name), NULL, NULL))
            return &d->entry;
    }
    return NULL;
}

int slab_closedir(struct Directory *d) {
    int ok = FindClose(d->handle);
    free(d);
    return ok ? 0 : -1;
}

// Resolve drive paths and normalize separators for Slab's portable references.
int slab_absolute(const char *path, char *out, int size) {
    wchar_t w[32768], full[32768];
    if (!wide(path, w)) return 0;
    DWORD len = GetFullPathNameW(w, 32768, full, NULL);
    if (!len || len >= 32768) return 0;
    for (DWORD i = 0; i < len; ++i) if (full[i] == L'\\') full[i] = L'/';
    return WideCharToMultiByte(CP_UTF8, 0, full, -1, out, size, NULL, NULL);
}

int slab_replace(const char *from, const char *to) {
    wchar_t src[32768], dst[32768];
    if (!wide(from, src) || !wide(to, dst)) return -1;
    return MoveFileExW(src, dst, MOVEFILE_REPLACE_EXISTING) ? 0 : -1;
}
