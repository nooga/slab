// Linux file panels and desktop integration. Pass paths as argv, never shell text.
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

static int succeeded(pid_t pid) {
    int status;
    while (waitpid(pid, &status, 0) < 0)
        if (errno != EINTR) return 0;
    return WIFEXITED(status) && WEXITSTATUS(status) == 0;
}

static char *panel(char *title, char *mode, const char *initial) {
    int fd[2];
    if (pipe2(fd, O_CLOEXEC)) return NULL;
    char *filename = NULL;
    if (initial && *initial && asprintf(&filename, "--filename=%s", initial) < 0)
        goto fail;
    char *args[] = {"zenity", "--file-selection", "--title", title, mode, filename, NULL};
    posix_spawn_file_actions_t actions;
    if (posix_spawn_file_actions_init(&actions)) goto fail;
    pid_t pid;
    int err = posix_spawn_file_actions_adddup2(&actions, fd[1], STDOUT_FILENO);
    if (!err) err = posix_spawnp(&pid, args[0], &actions, NULL, args, environ);
    posix_spawn_file_actions_destroy(&actions);
    if (err) goto fail;
    free(filename);
    close(fd[1]);
    FILE *stream = fdopen(fd[0], "r");
    char *line = NULL;
    size_t cap = 0;
    ssize_t len = stream ? getline(&line, &cap, stream) : -1;
    if (stream) fclose(stream); else close(fd[0]);
    if (succeeded(pid) && len > 1 && line[len-1] == '\n') {
        line[len-1] = 0;
        return line;
    }
    free(line);
    return NULL;
fail:
    free(filename);
    close(fd[0]);
    close(fd[1]);
    return NULL;
}

char *slab_open_project_dialog(void) { return panel("Open .slab project folder", "--directory", NULL); }
static char *save(char *title, const char *name, const char *ext) {
    char *path = panel(title, "--save", name);
    if (!path) return NULL;
    const char *dot = strrchr(path, '.');
    if (!dot || strcasecmp(dot + 1, ext)) {
        char *full = NULL;
        int n = asprintf(&full, "%s.%s", path, ext);
        free(path);
        if (n < 0) return NULL;
        path = full;
    }
    if (!access(path, F_OK)) {
        char *args[] = {"zenity", "--question", "--title", "Replace existing file?", "--no-markup", "--text", path, NULL};
        pid_t pid;
        if (posix_spawnp(&pid, args[0], NULL, NULL, args, environ) || !succeeded(pid)) {
            free(path);
            return NULL;
        }
    }
    return path;
}
char *slab_save_project_dialog(const char *name) { return save("Save project", name, "slab"); }
char *slab_open_audio_dialog(void) { return panel("Open audio", NULL, NULL); }
char *slab_open_keymap_dialog(void) { return panel("Open keymap", NULL, NULL); }
char *slab_save_audio_dialog(const char *name, const char *ext) {
    return save("Save audio", name, ext);
}
char *slab_choose_folder_dialog(const char *start) { return panel("Choose folder", "--directory", start); }
void slab_free_dialog_path(char *path) { free(path); }

static int gio(char *action, const char *target) {
    char *args[] = {"gio", action, "--", (char *)target, NULL};
    pid_t pid;
    return !posix_spawnp(&pid, args[0], NULL, NULL, args, environ) && succeeded(pid);
}
int slab_trash(const char *path) { return gio("trash", path); }
void slab_open(const char *target) { gio("open", target); }
void slab_reveal(const char *path) {
    char *parent = strdup(path);
    if (!parent) return;
    char *slash = strrchr(parent, '/');
    if (slash) slash[slash == parent] = 0;
    slab_open(slash ? parent : ".");
    free(parent);
}
