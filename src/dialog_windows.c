// Windows desktop dialogs.
#include <windows.h>
#include <shlobj.h>
#include <commdlg.h>

int slab_process_alive(int pid) {
    HANDLE p = OpenProcess(SYNCHRONIZE, FALSE, pid);
    if (!p) return GetLastError() == ERROR_ACCESS_DENIED;
    int alive = WaitForSingleObject(p, 0) != WAIT_OBJECT_0;
    CloseHandle(p);
    return alive;
}

static int wide(const char *s, wchar_t *out) {
    return MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, s, -1, out, MAX_PATH);
}

static char *path_utf8(wchar_t *w) {
    for (wchar_t *p = w; *p; ++p) if (*p == L'\\') *p = L'/';
    int n = WideCharToMultiByte(CP_UTF8, 0, w, -1, NULL, 0, NULL, NULL);
    char *result = n ? malloc(n) : NULL;
    if (result) WideCharToMultiByte(CP_UTF8, 0, w, -1, result, n, NULL, NULL);
    return result;
}

void slab_free_dialog_path(char *p) { free(p); }

static char *folder(const wchar_t *title) {
    HRESULT hr = CoInitializeEx(NULL, COINIT_APARTMENTTHREADED);
    BROWSEINFOW b = {0};
    b.hwndOwner = GetActiveWindow();
    b.lpszTitle = title;
    b.ulFlags = BIF_RETURNONLYFSDIRS | (SUCCEEDED(hr) ? BIF_NEWDIALOGSTYLE : 0);
    PIDLIST_ABSOLUTE id = SHBrowseForFolderW(&b);
    wchar_t path[MAX_PATH];
    char *result = id && SHGetPathFromIDListW(id, path) ? path_utf8(path) : NULL;
    CoTaskMemFree(id);
    if (SUCCEEDED(hr)) CoUninitialize();
    return result;
}

static char *panel(const char *name, const char *ext, const wchar_t *filter) {
    wchar_t path[MAX_PATH] = {0}, suffix[MAX_PATH];
    if (name && !wide(name, path)) return NULL;
    OPENFILENAMEW p = {0};
    p.lStructSize = sizeof(p);
    p.hwndOwner = GetActiveWindow();
    p.lpstrFile = path;
    p.nMaxFile = MAX_PATH;
    p.lpstrFilter = filter;
    if (ext && wide(ext, suffix)) p.lpstrDefExt = suffix;
    p.Flags = OFN_NOCHANGEDIR | OFN_PATHMUSTEXIST | (name ? OFN_OVERWRITEPROMPT : OFN_FILEMUSTEXIST);
    if (name ? !GetSaveFileNameW(&p) : !GetOpenFileNameW(&p)) return NULL;
    return path_utf8(path);
}

char *slab_open_project_dialog(void) { return folder(L"Select a .slab project folder"); }
char *slab_choose_folder_dialog(const char *start) { return folder(L"Select folder"); }
char *slab_save_project_dialog(const char *name) { return panel(name, "slab", L"Slab project\0*.slab\0"); }
char *slab_open_audio_dialog(void) { return panel(NULL, NULL, L"Audio\0*.wav;*.flac;*.mp3;*.aif;*.aiff\0All files\0*.*\0"); }
char *slab_open_keymap_dialog(void) { return panel(NULL, NULL, L"All files\0*.*\0"); }
char *slab_save_audio_dialog(const char *name, const char *ext) { return panel(name, ext, L"All files\0*.*\0"); }

void slab_open(const char *target) {
    wchar_t w[MAX_PATH];
    if (!wide(target, w)) return;
    if (wcsncmp(w, L"https://", 8) && wcsncmp(w, L"http://", 7)) {
        DWORD a = GetFileAttributesW(w);
        if (a == INVALID_FILE_ATTRIBUTES || !(a & FILE_ATTRIBUTE_DIRECTORY)) return;
    }
    ShellExecuteW(GetActiveWindow(), L"open", w, NULL, NULL, SW_SHOWNORMAL);
}

void slab_reveal(const char *path) {
    wchar_t w[MAX_PATH], full[MAX_PATH];
    if (!wide(path, w)) return;
    DWORD len = GetFullPathNameW(w, MAX_PATH, full, NULL);
    if (!len || len >= MAX_PATH) return;
    HRESULT hr = CoInitialize(NULL);
    PIDLIST_ABSOLUTE id = ILCreateFromPathW(full);
    if (id) {
        SHOpenFolderAndSelectItems(id, 0, NULL, 0);
        ILFree(id);
    }
    if (SUCCEEDED(hr)) CoUninitialize();
}

int slab_trash(const char *path) {
    wchar_t w[MAX_PATH], full[MAX_PATH+1] = {0};
    if (!wide(path, w)) return 0;
    DWORD len = GetFullPathNameW(w, MAX_PATH, full, NULL);
    if (!len || len >= MAX_PATH) return 0;
    SHFILEOPSTRUCTW op = {0};
    op.hwnd = GetActiveWindow();
    op.wFunc = FO_DELETE;
    op.pFrom = full;
    op.fFlags = FOF_ALLOWUNDO | FOF_WANTNUKEWARNING;
    return SHFileOperationW(&op) == 0 && !op.fAnyOperationsAborted;
}
