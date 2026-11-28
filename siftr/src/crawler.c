#include "../include/siftr.h"

#include <fts.h>
#include <sys/stat.h>
#include <errno.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <fcntl.h>
#include <unistd.h>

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


/* Content indexing is deliberately conservative. Siftr indexes ordinary text
   and source files, not secrets, binaries, or package internals. */
#define SIFTR_MAX_TEXT_FILE (128u * 1024u)


static int siftr_path_has_hidden_component(const char *path) {
    const char *p = path;
    while (*p != '\0') {
        while (*p == '/') p++;
        const char *start = p;
        while (*p != '\0' && *p != '/') p++;
        size_t length = (size_t)(p - start);

        if (length > 1 && start[0] == '.' &&
            !(length == 2 && start[1] == '.')) {
            return 1;
        }
    }
    return 0;
}

static int siftr_is_sensitive_file(const char *name) {
    static const char *suffixes[] = {
        ".pem", ".key", ".p12", ".pfx", ".mobileprovision", NULL
    };

    if (strcasecmp(name, ".env") == 0 ||
        strncasecmp(name, ".env.", 5) == 0 ||
        strncasecmp(name, "id_rsa", 6) == 0 ||
        strncasecmp(name, "id_ed25519", 10) == 0 ||
        strcasestr(name, "credential") != NULL ||
        strcasestr(name, "secret") != NULL) {
        return 1;
    }

    for (size_t i = 0; suffixes[i] != NULL; i++) {
        size_t n = strlen(name), s = strlen(suffixes[i]);
        if (n >= s && strcasecmp(name + n - s, suffixes[i]) == 0) {
            return 1;
        }
    }

    return 0;
}

static int siftr_is_text_file(const char *name) {
    const char *ext = strrchr(name, '.');
    if (ext == NULL) {
        return strcasecmp(name, "README") == 0 ||
               strcasecmp(name, "LICENSE") == 0 ||
               strcasecmp(name, "Makefile") == 0 ||
               strcasecmp(name, "Dockerfile") == 0;
    }

    static const char *extensions[] = {
        ".txt", ".md", ".markdown", ".rst",
        ".c", ".h", ".m", ".mm", ".cc", ".cpp", ".hpp",
        ".java", ".py", ".js", ".jsx", ".ts", ".tsx",
        ".json", ".yaml", ".yml", ".toml", ".ini", ".conf",
        ".sh", ".zsh", ".bash", ".html", ".htm", ".css", ".xml",
        ".sql", ".swift", ".go", ".rs", ".log", ".csv", ".plist",
        ".rb", ".php", ".vue", ".svelte", ".gradle", ".properties",
        ".ipynb", ".rtf", NULL
    };

    for (size_t i = 0; extensions[i] != NULL; i++) {
        if (strcasecmp(ext, extensions[i]) == 0) return 1;
    }
    return 0;
}

static int siftr_read_text_file(const char *path, uint64_t file_size,
                                char **out_text, size_t *out_length) {
    *out_text = NULL;
    *out_length = 0;

    if (file_size == 0 || file_size > SIFTR_MAX_TEXT_FILE) return 0;

    int fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW);
    if (fd < 0) return 0;

    size_t capacity = (size_t)file_size;
    char *buffer = malloc(capacity + 1);
    if (buffer == NULL) {
        close(fd);
        return -1;
    }

    size_t used = 0;
    while (used < capacity) {
        ssize_t n = read(fd, buffer + used, capacity - used);
        if (n < 0) {
            if (errno == EINTR) continue;
            free(buffer);
            close(fd);
            return 0;
        }
        if (n == 0) break;
        used += (size_t)n;
    }
    close(fd);

    if (used == 0) {
        free(buffer);
        return 0;
    }

    size_t controls = 0;
    for (size_t i = 0; i < used; i++) {
        unsigned char c = (unsigned char)buffer[i];
        if (c == '\0') {
            free(buffer);
            return 0; /* binary */
        }
        if (c < 0x20 && c != '\n' && c != '\r' && c != '\t') controls++;
    }
    if (controls * 100 > used) {
        free(buffer);
        return 0;
    }

    buffer[used] = '\0';
    *out_text = buffer;
    *out_length = used;
    return 1;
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

        /* Attach a small, bounded text snapshot to eligible files. The search
           engine uses it as a lower-priority signal alongside name/path hits. */
        if (!is_directory &&
            !siftr_should_exclude(entry->fts_path, entry->fts_name) &&
            !siftr_path_has_hidden_component(entry->fts_path) &&
            !siftr_is_sensitive_file(entry->fts_name) &&
            siftr_is_text_file(entry->fts_name)) {
            char *text = NULL;
            size_t text_length = 0;
            int read_result = siftr_read_text_file(
                entry->fts_path, file_size, &text, &text_length
            );
            if (read_result > 0) {
                size_t file_index = index->count - 1;
                if (siftr_index_set_content(index, file_index, text, text_length) != 0 &&
                    stats != NULL) {
                    stats->errors_encountered++;
                }
                free(text);
            }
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