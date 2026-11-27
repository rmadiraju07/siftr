
#ifndef SIFTR_H
#define SIFTR_H

#include <stdint.h>
#include <stddef.h>

typedef struct {
    char *path;
    char *name;
    uint64_t size;
    int is_directory;
} SiftrFile;

typedef struct {
    SiftrFile *files;
    size_t count;
    size_t capacity;
} SiftrIndex;

typedef struct {
    size_t files_indexed;
    size_t directories_indexed;
    size_t entries_skipped;
    size_t errors_encountered;
} SiftrCrawlStats;

typedef struct {
    size_t index;
    int score;
} SiftrResult;

void siftr_index_init(SiftrIndex *index);

int siftr_index_add(
    SiftrIndex *index,
    const char *path,
    const char *name,
    uint64_t size,
    int is_directory
);

void siftr_index_free(SiftrIndex *index);

int siftr_crawl(
    SiftrIndex *index,
    const char *root_path,
    SiftrCrawlStats *stats
);

int siftr_search(
    const SiftrIndex *index,
    const char *query,
    SiftrResult **results,
    size_t *result_count
);

#endif