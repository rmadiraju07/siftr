#include "../include/siftr.h"

#include <fts.h>
#include <sys/stat.h>
#include <errno.h>
#include <stdint.h>
#include <string.h>

static int siftr_should_exclude(const char *path, const char *name) {
    const char *excluded_names[] = {
        ".git",
        ".Trash",
        "node_modules",
        "__pycache__",
        "Library",
        NULL
    };

    const char *excluded_paths[] = {
        "/System/Volumes",
        "/private/var/folders",
        "/Library/Caches",
        NULL
    };

    for (size_t i = 0; excluded_names[i] != NULL; i++) {
        if (strcmp(name, excluded_names[i]) == 0) {
            return 1;
        }
    }

    for (size_t i = 0; excluded_paths[i] != NULL; i++) {
        size_t length = strlen(excluded_paths[i]);

        if (strcmp(path, excluded_paths[i]) == 0 ||
            (strncmp(path, excluded_paths[i], length) == 0 &&
             path[length] == '/')) {
            return 1;
        }
    }

    return 0;
}

static int siftr_is_app_bundle(const char *name) {
    size_t length = strlen(name);

    return length > 4 && strcmp(name + length - 4, ".app") == 0;
}

int siftr_crawl(
    SiftrIndex *index,
    const char *root_path,
    SiftrCrawlStats *stats
) {
    if (index == NULL || root_path == NULL || root_path[0] == '\0') {
        return -1;
    }

    if (stats != NULL) {
        memset(stats, 0, sizeof(*stats));
    }

    char *paths[] = {
        (char *)root_path,
        NULL
    };

    FTS *tree = fts_open(paths, FTS_PHYSICAL | FTS_NOCHDIR, NULL);

    if (tree == NULL) {
        return -1;
    }

    FTSENT *entry;
    int result = 0;

    for (;;) {
        errno = 0;
        entry = fts_read(tree);

        if (entry == NULL) {
            if (errno != 0) {
                result = -1;

                if (stats != NULL) {
                    stats->errors_encountered++;
                }
            }

            break;
        }

        if (entry->fts_info == FTS_DNR ||
            entry->fts_info == FTS_ERR ||
            entry->fts_info == FTS_NS) {

            if (stats != NULL) {
                stats->entries_skipped++;
                stats->errors_encountered++;
            }

            continue;
        }

        if (entry->fts_info == FTS_D &&
            siftr_should_exclude(entry->fts_path, entry->fts_name)) {

            if (fts_set(tree, entry, FTS_SKIP) != 0) {
                result = -1;

                if (stats != NULL) {
                    stats->errors_encountered++;
                }

                break;
            }

            if (stats != NULL) {
                stats->entries_skipped++;
            }

            continue;
        }

        if (entry->fts_info != FTS_F &&
            entry->fts_info != FTS_D) {
            continue;
        }

        if (entry->fts_statp == NULL) {
            if (stats != NULL) {
                stats->entries_skipped++;
            }

            continue;
        }

        int is_directory = (entry->fts_info == FTS_D);
        uint64_t file_size = 0;

        if (entry->fts_statp->st_size >= 0) {
            file_size = (uint64_t)entry->fts_statp->st_size;
        }

        if (siftr_index_add(
                index,
                entry->fts_path,
                entry->fts_name,
                file_size,
                is_directory
            ) != 0) {

            result = -1;

            if (stats != NULL) {
                stats->errors_encountered++;
            }

            break;
        }

        if (stats != NULL) {
            if (is_directory) {
                stats->directories_indexed++;
            } else {
                stats->files_indexed++;
            }
        }

        /* Index an application bundle itself, but not the thousands of
           internal files inside it. */
        if (is_directory && siftr_is_app_bundle(entry->fts_name)) {
            if (fts_set(tree, entry, FTS_SKIP) != 0) {
                result = -1;

                if (stats != NULL) {
                    stats->errors_encountered++;
                }

                break;
            }
        }
    }

    if (fts_close(tree) != 0) {
        result = -1;

        if (stats != NULL) {
            stats->errors_encountered++;
        }
    }

    return result;
}