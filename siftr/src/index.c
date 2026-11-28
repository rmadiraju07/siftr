#include "../include/siftr.h"
#include <stdlib.h>
#include <stdint.h>
#include <string.h>

void siftr_index_init(SiftrIndex *index) {
    if (index == NULL) {
        return;
    }

    index->files = NULL;
    index->count = 0;
    index->capacity = 0;
    index->content_bytes = 0;
}

int siftr_index_add(SiftrIndex *index, const char *path, const char *name, uint64_t size, int is_directory) {
    if (index == NULL || path == NULL || name == NULL) {
        return -1;
    }

    if (index->count == index->capacity) {
        size_t new_capacity;

        if (index->capacity == 0) {
            new_capacity = 256;
        }

        else {
            if (index->capacity > SIZE_MAX / 2) {
                return -1;
            }

            new_capacity = index->capacity * 2;
        }

        if (new_capacity > SIZE_MAX / sizeof(SiftrFile)) {
            return -1;
        }

        SiftrFile *new_files = realloc(index->files, new_capacity * sizeof(SiftrFile));

        if (new_files == NULL) {
            return -1;
        }

        index->files = new_files;
        index->capacity = new_capacity;
    }

    size_t pathlen = strlen(path) + 1;
    size_t namelen = strlen(name) + 1;

    char *pathcopy = malloc(pathlen);
    char *namecopy = malloc(namelen);

    if (pathcopy == NULL || namecopy == NULL) {
        free(pathcopy);
        free(namecopy);
        return -1;
    }

    memcpy(pathcopy, path, pathlen);
    memcpy(namecopy, name, namelen);

    SiftrFile file = {
        .path = pathcopy,
        .name = namecopy,
        .size = size,
        .is_directory = is_directory,
        .content = NULL,
        .content_length = 0
    };

    index->files[index->count] = file;

    index->count++;

    return 0;
}


/* Keep content indexing bounded: text search should never turn the launcher
   into an unbounded memory cache. */
#define SIFTR_MAX_CONTENT_BYTES (32u * 1024u * 1024u)

int siftr_index_set_content(
    SiftrIndex *index,
    size_t file_index,
    const char *content,
    size_t content_length
) {
    if (index == NULL || content == NULL || file_index >= index->count) {
        return -1;
    }

    if (content_length == 0 ||
        content_length > SIFTR_MAX_CONTENT_BYTES ||
        index->content_bytes > SIFTR_MAX_CONTENT_BYTES - content_length) {
        return 0;
    }

    char *copy = malloc(content_length + 1);
    if (copy == NULL) {
        return -1;
    }

    memcpy(copy, content, content_length);
    copy[content_length] = '\0';

    SiftrFile *file = &index->files[file_index];
    if (file->content != NULL) {
        index->content_bytes -= file->content_length;
        free(file->content);
    }

    file->content = copy;
    file->content_length = content_length;
    index->content_bytes += content_length;
    return 0;
}

void siftr_index_free(SiftrIndex *index) {
    if (index == NULL) {
        return;
    }

    for (size_t i = 0; i < index->count; i++) {
        free(index->files[i].path);
        free(index->files[i].name);
        free(index->files[i].content);
    }

    free(index->files);

    index->files = NULL;
    index->count = 0;
    index->capacity = 0;
    index->content_bytes = 0;
}