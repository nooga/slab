// C headers fy calls into, translated by the build (zig 0.17 dropped @cImport).
#include <dirent.h>
#ifndef _WIN32
#include <dlfcn.h>
#endif
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <unistd.h>
#ifdef __APPLE__
#include <pthread.h>
#endif
#ifdef _WIN32
#include <io.h>
#include <direct.h>
#else
#include <sys/mman.h>
#endif
